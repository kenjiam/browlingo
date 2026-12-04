return (() => {
  "use strict";

  const horizontalSamples = [.02, .18, .34, .5, .66, .82, .98];
  const none = { kind: "plain" };
  const uncertain = { kind: "uncertain" };

  function opaqueRGB(value) {
    const match = /^rgb\((\d+),\s*(\d+),\s*(\d+)\)$/.exec(value);
    if (!match) return null;
    const channels = match.slice(1).map(Number);
    return channels.every(channel => channel <= 255) ? channels : null;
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
        const atBoundary = edge === "top" ? Math.abs(rect.top - view.top) <= 1
                                                 : Math.abs(rect.bottom - view.bottom) <= 1;
        if (css[edge] === "auto" || !atBoundary || depth < 12) continue;
        if (css.position === "sticky" && hasInnerScroller(element, style)) continue;
        pinned = element;
        candidate ??= element;
        break;
      }
      if (!pinned || pinned !== candidate) allSamplesMatch = false;
    }
    if (!candidate) return coverageUncertain ? uncertain : none;
    const rect = candidate.getBoundingClientRect();
    const width = view.right - view.left;
    if (!allSamplesMatch || coverageUncertain ||
        rect.left > view.left + width * .025 || rect.right < view.right - width * .025) return uncertain;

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
    return { kind: "solid", rgb };
  }

  function hasInnerScroller(element, style) {
    for (let ancestor = element.parentElement; ancestor?.parentElement?.parentElement; ancestor = ancestor.parentElement) {
      if (["auto", "scroll", "hidden", "overlay"].includes(style(ancestor).overflowY)) return true;
    }
    return false;
  }

  const handler = window.webkit?.messageHandlers.browserChrome;
  if (!handler || !document.documentElement) return null;

  globalThis.browlingoBrowserChrome?.stop();
  const events = new AbortController();
  const attributes = new MutationObserver(schedule);
  const children = new MutationObserver(schedule);
  const sizes = new ResizeObserver(schedule);
  let timer;
  let lastKey;
  let sequence = 0;

  function schedule() {
    if (timer === undefined) timer = setTimeout(() => sample(true), 80);
  }

  function sample(notify) {
    clearTimeout(timer);
    timer = undefined;
    const viewport = window.visualViewport;
    const watched = new Set([document.documentElement, document.body].filter(Boolean));
    let top = uncertain, bottom = uncertain;

    // Pin coordinates are in the layout viewport. Zoom can pan within that viewport while leaving
    // the physical chrome in place, so an inset edge at non-unit scale has no trustworthy color.
    if (viewport && Math.abs(viewport.scale - 1) <= .01 &&
        Math.abs(viewport.offsetLeft) <= 1 && Math.abs(viewport.offsetTop) <= 1 &&
        viewport.width >= 48 && viewport.height >= 48) {
      const view = { left: 0, top: 0, right: viewport.width, bottom: viewport.height };
      const styles = new Map();
      const hit = (x, y) => document.elementFromPoint(x, y);
      const style = element => {
        if (!styles.has(element)) styles.set(element, getComputedStyle(element));
        return styles.get(element);
      };
      top = edgeEvidence(view, "top", hit, style, watched);
      bottom = edgeEvidence(view, "bottom", hit, style, watched);
    }

    attributes.disconnect();
    for (const element of watched) {
      attributes.observe(element, { attributes: true, attributeFilter: ["style", "class", "hidden", "open"] });
    }
    const key = JSON.stringify([top, bottom]);
    if (notify && lastKey === key) return null;
    lastKey = key;
    const message = JSON.stringify({ token, sequence: ++sequence, top, bottom });
    if (notify) handler.postMessage(message);
    return message;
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

  globalThis.browlingoBrowserChrome = {
    token,
    stop() {
      clearTimeout(timer);
      events.abort();
      attributes.disconnect();
      children.disconnect();
      sizes.disconnect();
      delete globalThis.browlingoBrowserChrome;
    }
  };
  return sample(false);
})();
