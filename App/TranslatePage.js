(() => {
  "use strict";
  const hostname = location.hostname.toLowerCase().replace(/\.+$/, "");
  if (/(^|\.)(youtube\.com|youtube-nocookie\.com|youtu\.be)$/.test(hostname) || globalThis.browlingoTranslation) return;

  const blocked = [
    "script", "style", "noscript", "template", "svg", "math", "iframe", "nav", "input",
    "textarea", "select", "button", "label", "video", "audio", "code", "pre",
    "[contenteditable]", "[hidden]", '[aria-hidden="true"]', '[role="button"]', '[translate="no"]',
  ].join(",");
  const maxNodes = 8000;
  const maxSegments = 320;
  const maxText = 30000;
  const maxSegment = 1400;
  const active = new Map();
  const originalWrappers = new WeakSet();
  let selection;
  let pending;

  function rememberSelection() {
    const current = window.getSelection();
    if (current?.rangeCount && !current.isCollapsed) {
      selection = { range: current.getRangeAt(0).cloneRange(), at: performance.now() };
    }
  }

  document.addEventListener("selectionchange", rememberSelection);
  document.addEventListener("pointerdown", () => { selection = undefined; }, { capture: true, passive: true });

  function containsText(node) {
    const parent = node.parentElement;
    if (!parent || !node.isConnected || !/[\p{L}\p{N}]/u.test(node.data) || parent.closest(blocked)) return false;
    if (originalWrappers.has(parent)) return true;
    const style = getComputedStyle(parent);
    if (style.visibility !== "visible" || style.display === "none" || style.opacity === "0") return false;
    const bounds = document.createRange();
    bounds.selectNodeContents(node);
    return bounds.getClientRects().length > 0;
  }

  function collect(root, selectionRange, sampleOnly) {
    const segments = [];
    let sample = "";
    let count = 0;
    let length = 0;
    let partial = false;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let node = root.nodeType === Node.TEXT_NODE ? root : walker.nextNode();
    for (; node; node = walker.nextNode()) {
      if (++count > maxNodes || segments.length >= maxSegments || length >= maxText) {
        partial = true;
        break;
      }
      if (selectionRange && !selectionRange.intersectsNode(node)) continue;
      if (!containsText(node)) continue;
      const start = selectionRange?.startContainer === node ? selectionRange.startOffset : 0;
      const end = selectionRange?.endContainer === node ? selectionRange.endOffset : node.length;
      const fragment = node.data.slice(start, end);
      const text = fragment.trim();
      if (!text || !/[\p{L}\p{N}]/u.test(text)) continue;
      if (sample.length < 3000) sample += " " + text.slice(0, 2999 - sample.length);
      if (sampleOnly) {
        if (sample.length >= 2999) break;
        continue;
      }
      if (text.length > maxSegment || length + text.length > maxText) {
        partial = true;
        continue;
      }
      // Keep authored separating whitespace outside the replaced range.
      const leading = fragment.length - fragment.trimStart().length;
      const from = start + leading;
      segments.push({ node, parent: node.parentNode, original: node.data, from, to: from + text.length, text });
      length += text.length;
      if (!node.isConnected) break;
    }
    return { segments, sample, partial };
  }

  function capture(scope, token) {
    pending = undefined;
    if (!document.body || document.designMode === "on" || (scope !== "page" && scope !== "selection")) return { state: "unavailable" };
    if (active.size) return { state: "already-translated" };
    let range;
    if (scope === "selection") {
      rememberSelection();
      if (!selection || performance.now() - selection.at > 30000) return { state: "no-selection" };
      range = selection.range;
      if (range.collapsed || !range.commonAncestorContainer.isConnected) return { state: "no-selection" };
    }
    const root = range?.commonAncestorContainer ?? document.body;
    const captured = collect(root, range, false);
    if (!captured.segments.length) return { state: "empty" };
    pending = { token, scope, segments: captured.segments, partial: captured.partial };
    const sample = captured.sample.trim();
    return {
      state: "ready", sample,
      context: scope === "selection" && sample.length < 80 ? collect(document.body, null, true).sample.trim() : "",
      language: (document.documentElement.lang || "").slice(0, 64),
      partial: captured.partial,
      segments: captured.segments.map(({ text }, id) => ({ id, text })),
    };
  }

  function samplePage() {
    if (!document.body || document.designMode === "on") return { state: "unavailable" };
    const { sample } = collect(document.body, null, true);
    return {
      state: sample ? "ready" : "empty",
      sample: sample.trim(),
      language: (document.documentElement.lang || "").slice(0, 64),
    };
  }

  function setRecordStyle(record, only) {
    if (only) record.wrapper.style.setProperty("display", "none", "important");
    else record.wrapper.style.removeProperty("display");
    record.separator.hidden = only;
    if (only) record.display.style.removeProperty("font-style");
    else record.display.style.setProperty("font-style", "italic");
  }

  function clear(scope) {
    if (!scope || pending?.scope === scope) pending = undefined;
    for (const [key, records] of active) {
      if (scope && key !== scope) continue;
      for (const record of records) {
        record.host.remove();
        if (record.wrapper.isConnected) record.wrapper.replaceWith(...record.wrapper.childNodes);
      }
      active.delete(key);
    }
  }

  function apply(token, values, style, target) {
    if (pending?.token !== token || !Array.isArray(values) || values.length > maxSegments) return { count: 0, partial: true };
    const request = pending;
    pending = undefined;
    const records = [];
    const seen = new Set();
    for (const result of values) {
      if (!Number.isSafeInteger(result?.id) || seen.has(result.id) ||
          typeof result.text !== "string" || !result.text.trim() || result.text.length > 6000) continue;
      seen.add(result.id);
      const original = request.segments[result.id];
      const node = original?.node;
      if (!node?.isConnected || node.parentNode !== original.parent || node.data !== original.original ||
          originalWrappers.has(node.parentNode) || !containsText(node)) continue;
      const source = original.from ? node.splitText(original.from) : node;
      if (source.length > original.text.length) source.splitText(original.text.length);
      const wrapper = document.createElement("span");
      wrapper.style.setProperty("display", "contents", "important");
      originalWrappers.add(wrapper);
      const host = document.createElement("span");
      host.style.setProperty("display", "inline", "important");
      const shadow = host.attachShadow({ mode: "closed" });
      const separator = document.createElement("span");
      separator.textContent = " ";
      const display = document.createElement("span");
      display.lang = target;
      display.dir = "auto";
      display.style.setProperty("unicode-bidi", "isolate");
      display.style.setProperty("text-decoration-line", "none");
      // No translated text is parsed as HTML or exposed in an attribute.
      display.textContent = result.text;
      shadow.append(separator, display);
      source.before(wrapper);
      wrapper.append(source);
      wrapper.after(host);
      const record = { wrapper, host, separator, display };
      setRecordStyle(record, style === "translationOnly");
      records.push(record);
    }
    if (records.length) active.set(request.scope, records);
    return { count: records.length, partial: request.partial || records.length !== request.segments.length };
  }

  function setStyle(scope, style) {
    for (const [key, records] of active) {
      if (scope && key !== scope) continue;
      for (const record of records) setRecordStyle(record, style === "translationOnly");
    }
  }

  globalThis.browlingoTranslation = Object.freeze({ samplePage, capture, apply, clear, setStyle });
})();
