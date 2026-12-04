(() => {
  "use strict";

  const horizontalSamples = [.02, .18, .34, .5, .66, .82, .98];
  const none = "plain";
  const uncertain = "uncertain";

  function opaqueRGB(value) {
    const match = /^rgb\((\d+),\s*(\d+),\s*(\d+)\)$/.exec(value);
    return match ? match.slice(1).map(Number) : null;
  }

  function edgeEvidence(view, edge, hit, style, watched) {
    const y = edge === "top" ? view.top + 2 : view.bottom - 2;
    let candidate;
    let allSamplesMatch = true;
    let coverageUncertain = false;
    for (const fraction of horizontalSamples) {
      const x = view.left + (view.right - view.left) * fraction;
      let pinned;
      for (let element = hit(x, y); element; element = element.parentElement) {
        watched.add(element);
        if (["IFRAME", "FRAME", "OBJECT", "EMBED", "CANVAS", "VIDEO", "IMG", "svg"].includes(element.tagName)) {
          coverageUncertain = true;
        }
        const css = style(element);
        if (css.position !== "fixed" && css.position !== "sticky") {
          if (css.backgroundImage !== "none" || css.backdropFilter !== "none") coverageUncertain = true;
          continue;
        }
        const rect = element.getBoundingClientRect();
        const depth = edge === "top" ? rect.bottom - view.top : view.bottom - rect.top;
        const atBoundary = edge === "top" ? rect.top <= view.top + 1 : rect.bottom >= view.bottom - 1;
        if (css[edge] === "auto" || !atBoundary || depth < 12) continue;
        if (css.position === "sticky" && hasInnerScroller(element, style)) continue;
        pinned = element;
        candidate ??= element;
        break;
      }
      if (!pinned || pinned !== candidate) allSamplesMatch = false;
    }
    if (!candidate) return coverageUncertain ? uncertain : none;
    if (!allSamplesMatch || coverageUncertain) return uncertain;

    const css = style(candidate);
    const rgb = opaqueRGB(css.backgroundColor);
    if (!rgb || css.backgroundImage !== "none" || css.backgroundClip !== "border-box") return uncertain;
    for (let element = candidate; element; element = element.parentElement) {
      watched.add(element);
      const layer = style(element);
      if (layer.opacity !== "1" || layer.visibility !== "visible" || layer.filter !== "none" ||
          layer.backdropFilter !== "none" || layer.mixBlendMode !== "normal" ||
          layer.maskImage !== "none" || layer.clipPath !== "none" || layer.transform !== "none") return uncertain;
    }
    return rgb;
  }

  function hasInnerScroller(element, style) {
    for (let ancestor = element.parentElement; ancestor?.parentElement?.parentElement; ancestor = ancestor.parentElement) {
      if (["auto", "scroll", "hidden", "overlay"].includes(style(ancestor).overflowY)) return true;
    }
    return false;
  }

  if (typeof module === "object" && module.exports) {
    module.exports = { edgeEvidence };
    return;
  }

  globalThis.browlingoBrowserEdges?.stop();
  const events = new AbortController();
  const attributes = new MutationObserver(schedule);
  const children = new MutationObserver(schedule);
  const sizes = new ResizeObserver(schedule);
  let timer = null;
  let last;

  function schedule() {
    if (timer === null) timer = setTimeout(sample, 100);
  }

  function sample() {
    clearTimeout(timer);
    timer = null;
    const viewport = window.visualViewport;
    if (!viewport || !document.documentElement) return;
    const { offsetLeft: left, offsetTop: top, width, height, scale } = viewport;
    const view = { left, top, right: left + width, bottom: top + height };
    const watched = new Set([document.documentElement, document.body].filter(Boolean));
    const hit = (x, y) => document.elementFromPoint(x, y);
    const styles = new Map();
    const style = element => {
      if (!styles.has(element)) styles.set(element, getComputedStyle(element));
      return styles.get(element);
    };
    const evidence = ["top", "bottom"].map(edge => scale > 1.01 || width < 48 || height < 48
      ? uncertain : edgeEvidence(view, edge, hit, style, watched));
    attributes.disconnect();
    for (const element of watched) {
      attributes.observe(element, { attributes: true, attributeFilter: ["style", "class", "hidden", "open"] });
    }
    const serialized = JSON.stringify(evidence);
    if (last !== serialized) {
      last = serialized;
      window.webkit.messageHandlers.browserEdgeEvidence.postMessage({ token, evidence });
    }
  }

  const options = { signal: events.signal, passive: true };
  for (const event of ["scroll", "resize", "pageshow", "transitionend", "animationend"]) {
    window.addEventListener(event, schedule, { ...options, capture: true });
  }
  window.visualViewport?.addEventListener("scroll", schedule, options);
  window.visualViewport?.addEventListener("resize", schedule, options);
  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", schedule, options);
  children.observe(document.documentElement, { childList: true, subtree: true });
  sizes.observe(document.documentElement);
  globalThis.browlingoBrowserEdges = {
    token,
    stop() {
      clearTimeout(timer);
      events.abort();
      attributes.disconnect();
      children.disconnect();
      sizes.disconnect();
      delete globalThis.browlingoBrowserEdges;
    },
  };
  sample();
})();
