(() => {
  "use strict";
  const hostname = location.hostname.toLowerCase().replace(/\.+$/, "");
  if (/(^|\.)(youtube\.com|youtube-nocookie\.com|youtu\.be)$/.test(hostname) || globalThis.browlingoTranslation) return;

  const blocked = [
    "script", "style", "noscript", "template", "svg", "math", "iframe", "canvas",
    "nav", "footer", "form", "input", "textarea", "select", "button", "label",
    "video", "audio", "pre", "code", "time", "summary",
    "[contenteditable]", "[hidden]", "[inert]", "[onclick]:not(a)", "[tabindex]:not(a)",
    '[aria-hidden="true"]', '[aria-private="true"]', '[translate="no"]',
    '[role~="button"]', '[role~="textbox"]', '[role~="navigation"]', '[role~="menu"]', '[role~="toolbar"]',
  ].join(",");
  const semantic = new Set([
    "p", "h1", "h2", "h3", "h4", "h5", "h6", "header", "section", "article", "main", "aside",
    "blockquote", "figcaption", "figure", "caption", "td", "th", "tr", "thead", "tbody", "tfoot",
    "table", "li", "ul", "ol", "dl", "dt", "dd", "details",
  ]);
  const structural = new Set(["table", "tr", "thead", "tbody", "tfoot", "colgroup", "ul", "ol", "dl"]);
  const semanticRole = /^(article|comment|listitem|cell|gridcell|row|heading|feed|log)$/;
  const structuralRole = /^(table|grid|row|rowgroup|list)$/;
  const protectedInline = "a,abbr,b,bdi,bdo,cite,del,em,i,ins,kbd,mark,q,ruby,s,samp,small,strong,sub,sup,u,var,[style],[class],[lang],[dir],[role]";
  const headingSelector = "h1,h2,h3,h4,h5,h6,[role~=heading]";
  const prose = /^(p|h[1-6]|li|dt|dd|td|th|caption|blockquote|figcaption)$/;
  const layoutDisplay = /(?:^|[- ])(?:flex|grid|table|ruby|box)(?:$|[- ])/;
  const maxNodes = 8000;
  const maxDepth = 70;
  const maxUnits = 320;
  const maxText = 30000;
  const maxUnit = 1400;
  const hasWords = /[\p{L}\p{N}]/u;
  let selection;
  let pending;
  let active;
  let contentRevision = 0;
  const translationHosts = new WeakSet();

  function rememberSelection() {
    const current = window.getSelection();
    if (current?.rangeCount && !current.isCollapsed) {
      selection = { range: current.getRangeAt(0).cloneRange(), at: performance.now() };
    }
  }

  document.addEventListener("selectionchange", rememberSelection);
  document.addEventListener("pointerdown", () => { selection = undefined; }, { capture: true, passive: true });

  function isHidden(style) {
    return style.display === "none" || style.visibility !== "visible" || style.opacity === "0";
  }

  function insertionAllowed(owner, styleOf) {
    if (structural.has(owner.localName) || structuralRole.test(owner.getAttribute("role") || "") ||
        owner.closest("a, [role~='link']")) return false;
    const display = styleOf(owner).display;
    if (display === "inline" || (layoutDisplay.test(display) && display !== "table-cell" && display !== "table-caption")) {
      return false;
    }
    if (display !== "contents") return true;
    let box = owner.parentElement;
    while (box && styleOf(box).display === "contents") box = box.parentElement;
    return Boolean(box && !layoutDisplay.test(styleOf(box).display) && !structural.has(box.localName));
  }

  function boundary(element, display) {
    return semantic.has(element.localName) || semanticRole.test(element.getAttribute("role") || "") ||
      element.hasAttribute("data-author") || (display !== "inline" && display !== "contents");
  }

  function outsideHeaderMetadata(element) {
    const header = element.closest("header");
    return !header || element.closest(headingSelector)?.closest("header") === header;
  }

  function selectedPart(node, range, leading, trailing) {
    const from = Math.max(leading, range?.startContainer === node ? range.startOffset : 0);
    const to = Math.min(trailing, range?.endContainer === node ? range.endOffset : node.length);
    return from < to ? { node, parent: node.parentNode, data: node.data, from, to } : undefined;
  }

  function normalized(parts) {
    return parts.map(part => part.break ? "\n" : part.data.slice(part.from, part.to).replace(/\s+/gu, " "))
      .join("").replace(/ +/g, " ").replace(/ *\n */g, "\n").trim();
  }

  function rangeText(parts) {
    const first = parts[0], last = parts[parts.length - 1];
    const range = document.createRange();
    range.setStart(first.node, first.from);
    range.setEnd(last.node, last.to);
    return range.toString();
  }

  function collect(root, range, sampleOnly) {
    const units = [];
    const styles = new WeakMap();
    const styleOf = element => {
      if (!styles.has(element)) styles.set(element, getComputedStyle(element));
      return styles.get(element);
    };
    let sample = "";
    let length = 0;
    let visited = 0;
    let stopped = false;
    let partial = false;

    function inRange(node) { return !range || range.intersectsNode(node); }

    function count(depth) {
      if (++visited > maxNodes || depth > maxDepth) {
        partial = true;
        if (visited > maxNodes) stopped = true;
        return false;
      }
      return !stopped;
    }

    function consume(owner, run, anchor, safe) {
      const parts = run.filter(part => !part.break);
      if (!parts.length) return;
      const text = normalized(run);
      if (!hasWords.test(text)) return;
      if (sample.length < 3000) sample += (sample ? " " : "") + text.slice(0, 2999 - sample.length);
      if (sampleOnly) {
        if (sample.length >= 2999) stopped = true;
        return;
      }
      if (!safe || !anchor || text.length > maxUnit || length + text.length > maxText) {
        partial = true;
        return;
      }
      if (units.length >= maxUnits) {
        partial = true;
        stopped = true;
        return;
      }
      const meaningfulParts = parts.filter(part => hasWords.test(part.data.slice(part.from, part.to)));
      // In translation-only mode, keep authored link text and separately styled fragments usable.
      const preserveOriginal = !meaningfulParts.length || parts.some(part => {
        const formatted = part.node.parentElement.closest(protectedInline);
        return formatted && formatted !== owner && owner.contains(formatted);
      });
      const original = rangeText(parts);
      if (original.length > maxUnit * 3) {
        partial = true;
        return;
      }
      units.push({ text, parts, anchor, following: anchor.nextSibling, owner, parent: owner.parentNode, preserveOriginal, original });
      length += text.length;
    }

    function walk(owner, depth, alreadyVisited) {
      if ((!alreadyVisited && !count(depth)) || !inRange(owner) || owner.matches(blocked) || owner.isContentEditable ||
          isHidden(styleOf(owner))) return;
      const place = insertionAllowed(owner, styleOf);
      let run = [];
      let anchor;
      let precedingBreak = false;
      let runSize = 0;
      let overflow = false;

      function flush(safe = true) {
        if (overflow) partial = true;
        else consume(owner, run, anchor, safe && place);
        run = [];
        anchor = undefined;
        precedingBreak = false;
        runSize = 0;
        overflow = false;
      }

      function visit(node, branch, level) {
        if (translationHosts.has(node)) return;
        if (!count(level)) {
          overflow = true;
          return;
        }
        if (!inRange(node)) return;
        if (node.nodeType === Node.TEXT_NODE) {
          if (!node.data || !outsideHeaderMetadata(node.parentElement)) return;
          const part = selectedPart(node, range, 0, node.length);
          if (!part || overflow) return;
          runSize += part.to - part.from;
          if (runSize > maxUnit * 3) {
            // Discard the whole run rather than send a misleading partial paragraph.
            overflow = true;
            return;
          }
          const bounds = document.createRange();
          bounds.setStart(node, part.from);
          bounds.setEnd(node, part.to);
          if (node.data.slice(part.from, part.to).trim() && !bounds.getClientRects().length) return;
          run.push(part);
          anchor = branch;
          if (node.data.slice(part.from, part.to).trim()) precedingBreak = false;
          return;
        }
        if (node.nodeType !== Node.ELEMENT_NODE || isHidden(styleOf(node))) return;
        if (node.matches(blocked) || node.isContentEditable) {
          // Never join text across a skipped block, editor or separately authored region.
          if (boundary(node, styleOf(node).display) || node.isContentEditable) {
            flush(anchor !== branch || branch === node);
          }
          return;
        }
        if (node.localName === "br") {
          if (precedingBreak && !prose.test(owner.localName)) flush(branch === node);
          else {
            run.push({ break: true });
          }
          precedingBreak = true;
          return;
        }
        if (boundary(node, styleOf(node).display)) {
          // If a mixed inline/contents wrapper spans this boundary, a sibling after that wrapper would be misplaced.
          flush(anchor !== branch || branch === node);
          walk(node, level, true);
          return;
        }
        for (let child = node.firstChild; child && !stopped; child = child.nextSibling) visit(child, branch, level + 1);
      }

      for (let child = owner.firstChild; child && !stopped; child = child.nextSibling) visit(child, child, depth + 1);
      flush();
    }

    walk(root, 0, false);
    return { units, sample: sample.trim(), partial };
  }

  function capture(scope, token, refresh) {
    processChanges(observer.takeRecords());
    pending = undefined;
    if (!document.body || document.designMode === "on" || (scope !== "page" && scope !== "selection")) return { state: "unavailable" };
    if (refresh && (scope !== "page" || active?.scope !== "page")) return { state: "unavailable" };
    if (active && !refresh) return { state: "already-translated" };
    let range;
    if (scope === "selection") {
      rememberSelection();
      if (!selection || performance.now() - selection.at > 30000) return { state: "no-selection" };
      range = selection.range;
      if (range.collapsed || !range.commonAncestorContainer.isConnected) return { state: "no-selection" };
    }
    const captured = collect(document.body, range, false);
    if (refresh) {
      // Invalidation reveals changed originals. Leave still-current translations in place.
      const retained = new Set(active.records.map(record => record.unit.anchor));
      let remainingUnits = maxUnits - active.records.length;
      let remainingText = maxText - active.records.reduce((length, record) => length + record.unit.text.length, 0);
      captured.units = captured.units.filter(unit => {
        if (retained.has(unit.anchor)) return false;
        if (remainingUnits <= 0 || remainingText < unit.text.length) {
          captured.partial = true;
          return false;
        }
        remainingUnits -= 1;
        remainingText -= unit.text.length;
        return true;
      });
    } else if (!captured.units.length) return { state: "empty" };
    pending = { token, scope, units: captured.units, partial: captured.partial, refresh, revision: contentRevision };
    if (scope === "page") observe();
    return {
      state: "ready",
      sample: captured.sample,
      context: scope === "selection" && captured.sample.length < 80 ? collect(document.body, null, true).sample : "",
      language: (document.documentElement.lang || "").slice(0, 64),
      partial: captured.partial,
      segments: captured.units.map(({ text }, id) => ({ id, text })),
    };
  }

  function samplePage() {
    if (!document.body || document.designMode === "on") return { state: "unavailable" };
    const { sample } = collect(document.body, null, true);
    return { state: sample ? "ready" : "empty", sample, language: (document.documentElement.lang || "").slice(0, 64) };
  }

  function rgb(color) {
    const match = /^rgba?\(([\d.]+), ([\d.]+), ([\d.]+)(?:, ([\d.]+))?\)$/.exec(color);
    if (!match) return undefined;
    return { channels: match.slice(1, 4).map(Number), alpha: Number(match[4] ?? 1) };
  }

  function luminance(channels) {
    return channels.map(channel => {
      const value = channel / 255;
      return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
    }).reduce((sum, value, index) => sum + value * [0.2126, 0.7152, 0.0722][index], 0);
  }

  function canMute(owner) {
    const foreground = rgb(getComputedStyle(owner).color);
    if (foreground?.alpha !== 1) return false;
    for (let current = owner; current; current = current.parentElement) {
      const style = getComputedStyle(current);
      if (style.backgroundImage !== "none" || style.opacity !== "1") return false;
      const background = rgb(style.backgroundColor);
      if (!background || (background.alpha > 0 && background.alpha < 1)) return false;
      if (background.alpha === 1) {
        const muted = foreground.channels.map((channel, index) => channel * 0.9 + background.channels[index] * 0.1);
        const contrast = [luminance(muted), luminance(background.channels)].sort((a, b) => b - a);
        return (contrast[0] + 0.05) / (contrast[1] + 0.05) >= 4.5;
      }
    }
    return false;
  }

  function ownsCurrentSource(unit) {
    return unit.owner.isConnected && unit.owner.parentNode === unit.parent && unit.anchor.parentNode === unit.owner && unit.anchor.nextSibling === unit.following &&
      !unit.owner.closest(blocked) && !unit.owner.isContentEditable && !isHidden(getComputedStyle(unit.owner)) &&
      insertionAllowed(unit.owner, getComputedStyle) &&
      unit.parts.every(part => part.node.parentNode === part.parent && part.node.data === part.data &&
        !part.node.parentElement.closest(blocked) && outsideHeaderMetadata(part.node.parentElement)) && rangeText(unit.parts) === unit.original;
  }

  function reveal(record) {
    for (const { wrapper, prefix, suffix } of record.hidden) {
      prefix?.remove();
      suffix?.remove();
      if (wrapper.isConnected) wrapper.replaceWith(...wrapper.childNodes);
    }
    record.hidden = [];
  }

  function hide(record) {
    if (record.hidden.length || record.unit.preserveOriginal) return;
    for (const { node, from, to, data } of record.unit.parts) {
      if (!data.slice(from, to).trim()) continue;
      const wrapper = document.createElement("span");
      wrapper.style.setProperty("display", "none", "important");
      const prefix = from ? document.createTextNode(data.slice(0, from)) : undefined;
      const suffix = to < data.length ? document.createTextNode(data.slice(to)) : undefined;
      if (prefix) node.before(prefix);
      node.before(wrapper);
      if (suffix) node.after(suffix);
      wrapper.append(node);
      record.hidden.push({ wrapper, prefix, suffix });
    }
  }

  function renderStyle(record, only) {
    const replacing = only && !record.unit.preserveOriginal;
    if (replacing) hide(record);
    else reveal(record);
    record.display.style.fontSize = replacing ? "1em" : "0.92em";
    record.display.style.marginBlockStart = replacing ? "0" : "0.25em";
    record.replacing = replacing;
    updateTone(record);
  }

  function updateTone(record) {
    record.display.style.opacity = record.replacing || !canMute(record.unit.owner) ? "1" : "0.9";
  }

  window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
    for (const record of active?.records || []) updateTone(record);
  });

  function remove(record) {
    reveal(record);
    record.host.remove();
  }

  function discardChanged(changes) {
    if (!active) return false;
    const count = active.records.length;
    active.records = active.records.filter(record => {
      const { owner } = record.unit;
      const invalid = changes.length > maxNodes || !owner.isConnected || owner.parentNode !== record.unit.parent ||
        record.host.parentNode !== owner || owner.closest(blocked) || owner.isContentEditable || changes.some(change =>
          owner.contains(change.target) || (change.type === "attributes" && change.target.contains(owner))
        );
      if (invalid) remove(record);
      return !invalid;
    });
    const removed = active.records.length !== count;
    if (!active.records.length && active.scope === "selection") active = undefined;
    return removed;
  }

  function processChanges(changes) {
    if (!changes.length) return;
    observer.disconnect();
    const removed = discardChanged(changes);
    if (removed || changes.some(change => {
      if (change.type === "attributes") return true;
      const owner = change.type === "characterData" ? change.target.parentElement : change.target;
      if (owner?.closest?.(blocked) || owner?.isContentEditable) return false;
      if (change.type === "characterData") return hasWords.test(change.target.data);
      return [...change.addedNodes, ...change.removedNodes].some(node =>
        node.nodeType === Node.ELEMENT_NODE ? !node.matches(blocked) : hasWords.test(node.data || ""));
    })) {
      contentRevision += 1;
      if (active?.scope === "page" && !active.changed) {
        active.changed = true;
        window.webkit?.messageHandlers?.browlingoTranslationChanged?.postMessage(active.token);
      }
    }
    observe();
  }

  const observer = new MutationObserver(processChanges);

  function observe() {
    if (active || pending?.scope === "page") observer.observe(document.body, {
      childList: true, characterData: true, subtree: true, attributes: true,
      attributeFilter: ["contenteditable", "hidden", "inert", "aria-hidden", "aria-private", "translate", "role"],
    });
  }

  function clear(scope) {
    if (!scope || pending?.scope === scope) pending = undefined;
    if (active && scope && active.scope !== scope) return;
    observer.disconnect();
    for (const record of active?.records || []) remove(record);
    active = undefined;
    observe();
  }

  function apply(token, values, style, target) {
    if (!pending || pending.token !== token || !Array.isArray(values) || values.length > maxUnits) return { count: 0, partial: true };
    processChanges(observer.takeRecords());
    const request = pending;
    pending = undefined;
    if (request.refresh && (active?.scope !== "page" || active.target !== target)) return { count: 0, partial: true };
    const records = request.refresh ? active.records : [];
    const accepted = [];
    const seen = new Set();
    const only = (request.refresh ? active.style : style) === "translationOnly";
    let partial = request.partial;
    let changed = request.scope === "page" && request.revision !== contentRevision;
    for (const result of values) {
      if (!Number.isSafeInteger(result?.id) || seen.has(result.id) ||
          typeof result.text !== "string" || !result.text.trim() || result.text.length > 6000) continue;
      seen.add(result.id);
      const unit = request.units[result.id];
      if (!unit) continue;
      if (ownsCurrentSource(unit)) accepted.push({ unit, text: result.text });
      else if (request.scope === "page") changed = true;
    }
    observer.disconnect();
    for (const { unit, text } of accepted) {
      const host = document.createElement("span");
      translationHosts.add(host);
      host.style.setProperty("display", "block", "important");
      host.style.setProperty("font", "inherit", "important");
      host.style.setProperty("color", "inherit", "important");
      const shadow = host.attachShadow({ mode: "closed" });
      const display = document.createElement("span");
      display.lang = target;
      display.dir = "auto";
      display.style.cssText = "display:block;font-style:normal;font-weight:normal;line-height:1.45;overflow-wrap:anywhere;white-space:pre-line;unicode-bidi:isolate";
      // The translated string never enters the site's document text, CSS, or an HTML parser.
      display.textContent = text;
      shadow.append(display);
      unit.anchor.after(host);
      const record = { unit, host, display, hidden: [] };
      renderStyle(record, only);
      records.push(record);
    }
    if (records.length) {
      active = { scope: request.scope, records, token, target, style: only ? "translationOnly" : "parallel", changed };
    } else if (request.refresh) {
      active = { ...active, token, changed: true };
    }
    observe();
    partial ||= only && records.some(record => record.unit.preserveOriginal);
    return { count: records.length, partial: partial || accepted.length !== request.units.length, ...(changed && records.length ? { changed } : {}) };
  }

  function setStyle(scope, style) {
    if (!active || (scope && active.scope !== scope)) return;
    processChanges(observer.takeRecords());
    if (!active) return;
    observer.disconnect();
    for (const record of active.records) renderStyle(record, style === "translationOnly");
    active.style = style;
    observe();
  }

  globalThis.browlingoTranslation = Object.freeze({ samplePage, capture, apply, clear, setStyle });
})();
