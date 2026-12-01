(() => {
  "use strict";
  if (globalThis.browlingoSetReading) return;

  const doubleTapInterval = 550;
  const segmentation = new Intl.Segmenter(undefined, { granularity: "word" });
  let reading = false;
  let revision = 0;
  let previousLink = null;
  let previousTime = 0;
  let touchStyles;

  function send(message) {
    window.webkit.messageHandlers.browlingo.postMessage({ revision, ...message });
  }

  globalThis.browlingoSetReading = (enabled, nextRevision) => {
    if (nextRevision < revision) return;
    reading = enabled;
    revision = nextRevision;
    previousLink = null;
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

  function candidatesAt(event, link) {
    if (event.detail !== 0) {
      const range = document.caretRangeFromPoint(event.clientX, event.clientY);
      const node = range?.startContainer;
      if (node?.nodeType === Node.TEXT_NODE && (!link || link.contains(node))) {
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

  window.addEventListener("click", event => {
    if (!reading || !event.isTrusted || event.button !== 0 ||
        event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;

    const target = event.composedPath().find(node => node instanceof Element);
    if (!target || target.isContentEditable || target.closest("input, textarea, select")) {
      previousLink = null;
      send({ kind: "dismiss" });
      return;
    }

    const link = target.closest("a[href], area[href]");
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

    const candidates = candidatesAt(event, link);
    if (candidates.length) {
      const y = event.detail === 0 ? target.getBoundingClientRect().top : event.clientY;
      send({ kind: "lookup", candidates, upperHalf: y <= window.innerHeight / 2 });
    } else {
      send({ kind: "dismiss" });
    }
  }, { capture: true, passive: false });
})();
