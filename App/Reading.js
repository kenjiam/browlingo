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
  let previousLink = null;
  let previousTime = 0;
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
    previousLink = null;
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
      return;
    }

    touchPointers.add(event.pointerId);
    const elements = elementsOf(event);
    const link = elements.find(element => element.matches(linkSelector));
    if (link !== previousLink || touchPointers.size > 1) previousLink = null;
    touchTap = null;
    if (!event.isPrimary || touchPointers.size !== 1 || event.button !== 0 || isModified(event) ||
        link || !elements[0] || elements.some(isControl)) return;
    touchTap = { target: elements[0], x: event.clientX, y: event.clientY, time: event.timeStamp };
  }, passiveCapture);

  window.addEventListener("pointermove", event => {
    if (event.isTrusted && event.pointerType === "touch" && touchPointers.has(event.pointerId) &&
        touchTap && distance(event, touchTap) > tapSlop) touchTap = null;
  }, passiveCapture);

  function finishTouch(event) {
    if (!reading || !event.isTrusted || event.pointerType !== "touch" || !touchPointers.delete(event.pointerId)) return;
    const elements = elementsOf(event);
    const target = elements[0];
    recentTouchEnd = { target, x: event.clientX, y: event.clientY, time: event.timeStamp };
    const start = touchTap;
    touchTap = null;
    if (event.type === "pointercancel") {
      previousLink = null;
      return;
    }
    if (!start || !event.isPrimary || touchPointers.size ||
        isModified(event) || target !== start.target || event.timeStamp - start.time > tapDuration ||
        distance(event, start) > tapSlop ||
        elements.some(element => element.matches(linkSelector) || isControl(element))) return;
    eligibleTouchEnds.set(event, target);
  }

  window.addEventListener("pointerup", finishTouch, passiveCapture);
  window.addEventListener("pointercancel", finishTouch, passiveCapture);
  // Finish tracking in capture, but let the page handle the gesture before looking up a word.
  window.addEventListener("pointerup", event => {
    const target = eligibleTouchEnds.get(event);
    if (eligibleTouchEnds.delete(event) && reading && !event.defaultPrevented) {
      reportLookup(event, target, null);
    }
  }, { passive: true });

  function interruptTouch(event) {
    if (!reading || !event.isTrusted) return;
    touchTap = null;
    previousLink = null;
  }
  window.addEventListener("scroll", interruptTouch, passiveCapture);
  window.addEventListener("contextmenu", interruptTouch, passiveCapture);

  function followsTouch(event, target) {
    if (event.pointerType === "touch" || event.sourceCapabilities?.firesTouchEvents) return true;
    // Some WebKit click events do not identify their touch source.
    if (!recentTouchEnd?.target || event.detail === 0 || event.timeStamp - recentTouchEnd.time > compatibilityWindow ||
        distance(event, recentTouchEnd) > 2) return false;
    return recentTouchEnd.target.contains(target) || target.contains(recentTouchEnd.target);
  }

  window.addEventListener("click", event => {
    if (!reading || !event.isTrusted || event.button !== 0 || isModified(event)) return;

    const elements = elementsOf(event);
    const target = elements[0];
    if (!target || elements.some(isEditor)) {
      previousLink = null;
      send({ kind: "dismiss" });
      return;
    }

    const link = elements.find(element => element.matches(linkSelector));
    if (!link) {
      previousLink = null;
      if (followsTouch(event, target)) return;
      if (elements.some(isControl)) {
        send({ kind: "dismiss" });
        return;
      }
    }
    if (link && link === previousLink && performance.now() - previousTime <= doubleTapInterval) {
      previousLink = null;
      send({ kind: "dismiss" });
      return; // The original event reaches the page and WebKit on the second tap.
    }

    previousLink = link;
    previousTime = performance.now();
    if (link) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }

    reportLookup(event, target, link);
  }, { capture: true, passive: false });
})();
