(() => {
  "use strict";
  if (globalThis.browlingoSetReading) return;

  const doubleTapInterval = 550;
  const tapDuration = 350;
  const tapSlop = 10;
  const compatibilityWindow = 400;
  const linkSelector = "a[href], area[href]";
  const editorSelector = "input, textarea, select";
  const controlSelector = [
    "button", "label", "summary", "audio", "video", "[onclick]",
    ...["button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox",
      "menuitemradio", "option", "combobox", "slider", "spinbutton", "textbox", "searchbox", "treeitem"]
      .map(role => '[role~="' + role + '"]'),
  ].join(", ");
  const passiveCapture = { capture: true, passive: true };
  const touchPointers = new Set();
  const eligibleTouchEnds = new WeakMap();
  const segmentation = new Intl.Segmenter(undefined, { granularity: "word" });
  let reading = false;
  let revision = 0;
  let pendingLinkTap = null;
  let touchStyles;
  let touchTap = null;
  let recentTouchEnd = null;

  function send(message) {
    window.webkit.messageHandlers.browlingo.postMessage({ revision, ...message });
  }

  globalThis.browlingoSetReading = (enabled, nextRevision) => {
    if (nextRevision < revision) return;
    reading = enabled;
    revision = nextRevision;
    pendingLinkTap = null;
    touchPointers.clear();
    touchTap = null;
    recentTouchEnd = null;
    // Disable double-tap zoom in Reading Mode while preserving pinch zoom.
    if (!touchStyles) {
      touchStyles = new CSSStyleSheet();
      touchStyles.replaceSync("html, body, a, a * { touch-action: manipulation !important; }");
    }
    const styles = document.adoptedStyleSheets.filter(sheet => sheet !== touchStyles);
    if (enabled) styles.push(touchStyles);
    document.adoptedStyleSheets = styles;
  };

  function wordCandidates(text, offset) {
    const segment = segmentation.segment(text).containing(offset);
    if (!segment?.isWordLike) return [];
    const tail = text.slice(segment.index, segment.index + 48);
    if (/^[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]/u.test(tail)) {
      const run = tail.match(/^[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\u30fc]+/u)[0];
      const letters = Array.from(run).slice(0, 16);
      return letters.map((_, index) => letters.slice(0, letters.length - index).join(""));
    }
    return Array.from(segment.segment).length <= 128 ? [segment.segment] : [];
  }

  function candidatesAt(event, target, link, pointBased) {
    if (pointBased) {
      const range = document.caretRangeFromPoint(event.clientX, event.clientY);
      const node = range?.startContainer;
      if (node?.nodeType === Node.TEXT_NODE && (link ?? target).contains(node)) {
        const hit = document.createRange();
        const text = node.data;
        for (const index of [range.startOffset, range.startOffset - 1]) {
          if (index < 0 || index >= text.length) continue;
          hit.setStart(node, index);
          hit.setEnd(node, index + 1);
          if (Array.from(hit.getClientRects()).some(rect =>
            rect.left <= event.clientX && event.clientX <= rect.right &&
            rect.top <= event.clientY && event.clientY <= rect.bottom
          )) {
            const start = Math.max(0, index - 192);
            const candidates = wordCandidates(text.slice(start, index + 96), index - start);
            if (candidates.length) return candidates;
          }
        }
      }
    }
    if (!link) return [];
    const label = (link.getAttribute("aria-label") || link.textContent || "").trim().slice(0, 128);
    return label ? [...new Set([label, ...wordCandidates(label, 0)])] : [];
  }

  function reportLookup(event, target, link) {
    const pointBased = event.type !== "click" || event.detail !== 0;
    const candidates = candidatesAt(event, target, link, pointBased);
    if (candidates.length) {
      const y = pointBased ? event.clientY : target.getBoundingClientRect().top;
      send({ kind: "lookup", candidates, upperHalf: y <= window.innerHeight / 2 });
    } else {
      send({ kind: "dismiss" });
    }
  }

  function elementsOf(event) {
    return event.composedPath().filter(node => node instanceof Element);
  }

  function isEditor(element) {
    return element.isContentEditable || element.matches(editorSelector);
  }

  function isControl(element) {
    return isEditor(element) || element.matches(controlSelector);
  }

  function isModified(event) {
    return event.metaKey || event.ctrlKey || event.shiftKey || event.altKey;
  }

  function distance(event, point) {
    return Math.hypot(event.clientX - point.x, event.clientY - point.y);
  }

  window.addEventListener("pointerdown", event => {
    if (!reading || !event.isTrusted) return;
    if (event.pointerType !== "touch") {
      recentTouchEnd = null;
      if (pendingLinkTap?.source === "touch") pendingLinkTap = null;
      return;
    }

    touchPointers.add(event.pointerId);
    const previous = pendingLinkTap;
    pendingLinkTap = null;
    touchTap = null;
    const elements = elementsOf(event);
    const link = elements.find(element => element.matches(linkSelector));
    if (!event.isPrimary || touchPointers.size !== 1 || event.button !== 0 || isModified(event) ||
        !elements[0] || elements.some(link ? isEditor : isControl)) return;
    touchTap = { target: elements[0], link, previous, x: event.clientX, y: event.clientY, time: event.timeStamp };
  }, passiveCapture);

  window.addEventListener("pointermove", event => {
    if (event.isTrusted && event.pointerType === "touch" && touchPointers.has(event.pointerId) &&
        touchTap && distance(event, touchTap) > tapSlop) touchTap = null;
  }, passiveCapture);

  function finishTouch(event) {
    if (!reading || !event.isTrusted || event.pointerType !== "touch" || !touchPointers.delete(event.pointerId)) return;
    const elements = elementsOf(event);
    const target = elements[0];
    const link = elements.find(element => element.matches(linkSelector));
    recentTouchEnd = { target, link, x: event.clientX, y: event.clientY, time: event.timeStamp };
    const start = touchTap;
    touchTap = null;
    if (event.type !== "pointerup" || !start || !event.isPrimary || touchPointers.size ||
        isModified(event) || target !== start.target || link !== start.link ||
        event.timeStamp - start.time > tapDuration || distance(event, start) > tapSlop ||
        elements.some(link ? isEditor : isControl)) return;
    eligibleTouchEnds.set(event, start);
  }

  window.addEventListener("pointerup", finishTouch, passiveCapture);
  window.addEventListener("pointercancel", finishTouch, passiveCapture);
  // Finish tracking in capture, but let the page handle the pointer event first.
  window.addEventListener("pointerup", event => {
    const tap = eligibleTouchEnds.get(event);
    if (!eligibleTouchEnds.delete(event) || !reading || event.defaultPrevented) return;
    if (tap.link && completesLinkTap(tap.link, event.timeStamp, "touch", tap.previous)) {
      // iOS WebKit can omit one or both compatibility clicks during a double tap.
      // Dispatch a single activation on the original target so the link and page handlers run.
      tap.target.dispatchEvent(new MouseEvent("click", {
        bubbles: true, cancelable: true, composed: true, view: window, detail: 1,
        clientX: event.clientX, clientY: event.clientY,
      }));
    } else {
      reportLookup(event, tap.target, tap.link);
    }
  }, { passive: true });

  function interruptTouch(event) {
    if (!reading || !event.isTrusted) return;
    touchTap = null;
    pendingLinkTap = null;
  }
  window.addEventListener("scroll", interruptTouch, passiveCapture);
  window.addEventListener("contextmenu", interruptTouch, passiveCapture);

  function followsTouch(event, target, link) {
    if (event.pointerType === "touch" || event.sourceCapabilities?.firesTouchEvents) return true;
    // WebKit can report a touch compatibility click as a mouse event, adjusted to its link.
    if (!recentTouchEnd?.target || event.detail === 0 || event.timeStamp - recentTouchEnd.time > compatibilityWindow) {
      return false;
    }
    if (link) return link === recentTouchEnd.link;
    return distance(event, recentTouchEnd) <= 2 &&
      (recentTouchEnd.target.contains(target) || target.contains(recentTouchEnd.target));
  }

  function completesLinkTap(link, time, source, previous) {
    if (previous?.link === link && previous.source === source && time - previous.time <= doubleTapInterval) {
      pendingLinkTap = null;
      send({ kind: "dismiss" });
      return true;
    }
    pendingLinkTap = { link, time, source };
    return false;
  }

  window.addEventListener("click", event => {
    if (!reading || !event.isTrusted || event.button !== 0 || isModified(event)) return;

    const elements = elementsOf(event);
    const target = elements[0];
    if (!target || elements.some(isEditor)) {
      pendingLinkTap = null;
      send({ kind: "dismiss" });
      return;
    }

    const link = elements.find(element => element.matches(linkSelector));
    if (followsTouch(event, target, link)) {
      if (link) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
      return;
    }

    if (link) {
      if (completesLinkTap(link, event.timeStamp, "click", pendingLinkTap)) return;
      event.preventDefault();
      event.stopImmediatePropagation();
    } else {
      pendingLinkTap = null;
      if (elements.some(isControl)) {
        send({ kind: "dismiss" });
        return;
      }
    }
    reportLookup(event, target, link);
  }, { capture: true, passive: false });
})();
