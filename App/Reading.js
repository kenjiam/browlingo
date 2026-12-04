(() => {
  "use strict";
  const pageHost = globalThis.location?.hostname?.toLowerCase().replace(/\.+$/, "") ?? "";
  if (/^(?:[^.]+\.)*(?:youtube\.com|youtube-nocookie\.com|youtu\.be)$/.test(pageHost)) return;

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
  const graphemeSegmentation = new Intl.Segmenter(undefined, { granularity: "grapheme" });
  const studyInlineDisplays = new Set(["inline", "contents", "ruby", "ruby-base"]);
  const studyExcluded = "script, style, template, noscript, rt, rp, iframe, svg, canvas, select, textarea, button, " +
    "[hidden], [inert], [aria-hidden='true'], [aria-private='true']";
  const lookupInline = "b, em, i, mark, ruby, s, small, span, strong, u";
  const lookupBoundary = "[lang], [dir], [role], [tabindex], " + controlSelector;
  const dictionaryHighlight = "browlingo-dictionary-selection";
  let dictionaryStyles;
  let dictionaryTarget;
  let dictionaryObserver;
  let stopWebLookupLayoutWatch;
  let stopEPUBLookupFontRefresh;
  let dictionarySerial = 0;
  const japaneseRun = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\u3099\u309a\u30fc\u3005\u303b\ufe00-\ufe0f\u{e0100}-\u{e01ef}]+/gu;
  let reading = false;
  let revision = 0;
  let pendingLinkTap = null;
  let usesNativeDoubleTap = false;
  let usesNativePublicationTap = false;
  let allowsStudyContext = false;
  let usesEPUBLookupOverlay = false;
  let lastPublicationTap = null;
  let deferredLookup;
  let lastLinkActivation = null;
  let touchStyles;
  let touchTap = null;
  let recentTouchEnd = null;

  function send(message) {
    window.webkit.messageHandlers.browlingo.postMessage({ revision, ...message });
  }

  globalThis.browlingoSetReading = (enabled, nextRevision, hasNativeDoubleTap = false,
    hasNativePublicationTap = false, capturesStudyContext = false, isEPUB = false) => {
    if (nextRevision < revision) return;
    reading = enabled;
    revision = nextRevision;
    dictionaryTarget = undefined;
    clearDictionarySelection();
    usesNativeDoubleTap = hasNativeDoubleTap;
    usesNativePublicationTap = hasNativePublicationTap;
    allowsStudyContext = enabled && capturesStudyContext;
    usesEPUBLookupOverlay = isEPUB;
    lastPublicationTap = null;
    pendingLinkTap = null;
    lastLinkActivation = null;
    cancelDeferredLookup();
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

  function japaneseContext(text, offset) {
    const from = Math.max(0, offset - 28);
    const localOffset = offset - from;
    for (const run of text.slice(from, offset + 28).matchAll(japaneseRun)) {
      if (run.index <= localOffset && localOffset < run.index + run[0].length) {
        const at = localOffset - run.index;
        const before = Array.from(run[0].slice(0, at)).slice(-12).join("");
        const after = Array.from(run[0].slice(at)).slice(0, 13).join("");
        return { text: before + after, offset: before.length };
      }
    }
    return undefined;
  }

  function lookupAnchor(rect, usesVisualViewportOrigin = false) {
    if (!rect) return undefined;
    const viewport = window.visualViewport;
    const width = viewport?.width ?? window.innerWidth;
    const height = viewport?.height ?? window.innerHeight;
    const x = usesVisualViewportOrigin ? 0 : (viewport?.offsetLeft ?? 0);
    const y = usesVisualViewportOrigin ? 0 : (viewport?.offsetTop ?? 0);
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) return undefined;
    const clamp = value => Math.max(0, Math.min(1, value));
    const anchor = [clamp((rect.left - x) / width), clamp((rect.top - y) / height),
      clamp((rect.right - x) / width), clamp((rect.bottom - y) / height)];
    return anchor[0] < anchor[2] && anchor[1] < anchor[3] ? anchor : undefined;
  }

  function epubViewport() {
    const viewport = window.visualViewport;
    const page = document.scrollingElement;
    if (!viewport || !page || Math.abs(viewport.scale - 1) > 0.01 ||
        viewport.width < 32 || viewport.height < 32 || page.scrollWidth > page.clientWidth + 2) return;
    return viewport;
  }

  function glyphRect(node, offset) {
    if (node?.nodeType !== Node.TEXT_NODE || offset < 0 || offset >= node.length ||
        !node.data[offset].trim()) return;
    const style = getComputedStyle(node.parentElement);
    if (style.writingMode !== "horizontal-tb" || style.visibility !== "visible" ||
        node.parentElement.closest("rt, rp, [hidden]")) return;
    const range = document.createRange();
    range.setStart(node, offset);
    range.setEnd(node, offset + 1);
    return Array.from(range.getClientRects()).find(rect => rect.width > 0 && rect.height > 0);
  }

  globalThis.browlingoEPUBLocation = () => {
    const viewport = epubViewport();
    if (!viewport || !document.body) return;
    if (window.scrollY <= 1) return null;
    const { offsetLeft, offsetTop, width, height } = viewport;
    // Locate a glyph near the top of the viewport, including in a paragraph taller than the screen.
    for (let dy = 4; dy < Math.min(200, height); dy += 12) {
      const y = offsetTop + dy;
      for (const fraction of [0.5, 0.25, 0.75, 0.05, 0.95]) {
        const caret = document.caretRangeFromPoint(offsetLeft + width * fraction, y);
        if (!caret || !document.body.contains(caret.startContainer)) continue;
        const node = caret.startContainer;
        for (const offset of [caret.startOffset, caret.startOffset - 1]) {
          const rect = glyphRect(node, offset);
          if (!rect || rect.top > y || rect.bottom < y ||
              rect.right <= offsetLeft || rect.left >= offsetLeft + width) continue;
          const nodePath = [];
          for (let child = node; child !== document.body; child = child.parentNode) {
            nodePath.push(Array.prototype.indexOf.call(child.parentNode.childNodes, child));
          }
          return { nodePath: nodePath.reverse(), offset, lineTop: Math.round(rect.top - offsetTop) };
        }
      }
    }
    return null;
  };

  globalThis.browlingoRestoreEPUBLocation = async (nodePath, offset, lineTop) => {
    // Local resources have loaded. Let fonts settle and give WebKit a layout frame before scrolling.
    const initialURL = location.href;
    const input = new AbortController();
    let interacted = false;
    const options = { once: true, passive: true, signal: input.signal };
    for (const event of ["pointerdown", "touchstart", "wheel", "keydown"]) {
      addEventListener(event, () => { interacted = true; }, options);
    }
    try {
      await document.fonts.ready;
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      const viewport = epubViewport();
      if (!viewport || interacted || initialURL !== location.href || window.scrollY > 1) return;
      const node = nodePath.reduce((parent, index) => parent?.childNodes[index], document.body);
      const rect = glyphRect(node, offset);
      if (!rect) return;
      const page = document.scrollingElement;
      const top = window.scrollY + rect.top - viewport.offsetTop - lineTop;
      window.scrollTo({ top: Math.max(0, Math.min(top, page.scrollHeight - page.clientHeight)), behavior: "instant" });
    } finally {
      input.abort();
    }
  };

  function clearDictionarySelection() {
    stopEPUBLookupFontRefresh?.();
    stopEPUBLookupFontRefresh = undefined;
    stopWebLookupLayoutWatch?.();
    stopWebLookupLayoutWatch = undefined;
    dictionaryObserver?.disconnect();
    dictionaryObserver = undefined;
    if (!usesEPUBLookupOverlay) globalThis.CSS?.highlights?.delete(dictionaryHighlight);
  }

  function watchEPUBLookupFonts(target, expectedRevision) {
    const fonts = document.fonts;
    if (!fonts) return;
    let active = true;
    let pending;
    const refreshWhenReady = () => {
      const ready = fonts.ready;
      if (ready === pending) return;
      pending = ready;
      // Font readiness waits for layout, including when a face fails to load.
      ready.then(() => {
        if (active && pending === ready && revision === expectedRevision && dictionaryTarget === target &&
            target.node.isConnected && target.node.data === target.original) {
          send({ kind: "epubLookupFontLayout", unit: target.unit });
        }
      });
    };
    const loading = event => { if (event.isTrusted) refreshWhenReady(); };
    fonts.addEventListener("loading", loading);
    if (fonts.status === "loading") refreshWhenReady();
    stopEPUBLookupFontRefresh = () => {
      active = false;
      fonts.removeEventListener("loading", loading);
    };
  }

  globalThis.browlingoShowDictionarySelection = (unit, expectedRevision, segments, visible) => {
    if (revision !== expectedRevision || (unit && dictionaryTarget?.unit !== unit)) return;
    if (!usesEPUBLookupOverlay || !unit || segments?.length === 0) clearDictionarySelection();
    if (!reading || !unit || (!usesEPUBLookupOverlay && (!globalThis.CSS?.highlights || !globalThis.Highlight))) return;
    if (dictionaryTarget.web) {
      showWebDictionarySelection(dictionaryTarget, segments, visible);
      return;
    }
    const { node, original, from, to } = dictionaryTarget;
    if (!node.isConnected || node.data !== original || !Array.isArray(segments) || !segments.length) return;
    const ranges = [];
    let end = from;
    let actual = "";
    for (const [start, next] of segments) {
      if (!Number.isInteger(start) || !Number.isInteger(next) || start < end || next <= start || next > to) return;
      const range = document.createRange();
      range.setStart(node, start);
      range.setEnd(node, next);
      ranges.push(range);
      actual += original.slice(start, next);
      end = next;
    }
    if (actual !== visible) return;
    if (usesEPUBLookupOverlay) {
      // WKWebView's EPUB range rects already start at the visual viewport origin.
      const anchors = ranges.flatMap(range => Array.from(range.getClientRects(), rect => lookupAnchor(rect, true)))
        .filter(Boolean).slice(0, 64);
      if (!stopEPUBLookupFontRefresh) watchEPUBLookupFonts(dictionaryTarget, expectedRevision);
      return anchors;
    }
    showWebHighlight(ranges);
    if (globalThis.MutationObserver) {
      dictionaryObserver = new MutationObserver(clearDictionarySelection);
      dictionaryObserver.observe(node, { characterData: true });
      if (node.parentNode) dictionaryObserver.observe(node.parentNode, { childList: true });
    }
  };

  function showWebHighlight(ranges) {
    if (!dictionaryStyles) {
      dictionaryStyles = new CSSStyleSheet();
      dictionaryStyles.replaceSync("::highlight(browlingo-dictionary-selection) { background-color: rgba(38, 132, 255, .3); }");
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, dictionaryStyles];
    }
    CSS.highlights.set(dictionaryHighlight, new Highlight(...ranges));
  }

  function isCurrentWebDictionaryTarget({ node, web }) {
    const current = captureWebDictionaryText(node, web.nodeOffset);
    return current && current.root === web.root && current.text === web.text &&
      current.pieces.length === web.pieces.length && current.pieces.every(({ node, from, to }, index) => {
        const saved = web.pieces[index];
        return node === saved.node && from === saved.from && to === saved.to;
      });
  }

  function watchWebLookupLayout(target) {
    const events = new AbortController();
    const options = { signal: events.signal, passive: true };
    let frame;
    function revalidate() {
      if (events.signal.aborted || frame !== undefined) return;
      frame = requestAnimationFrame(() => {
        frame = undefined;
        if (dictionaryTarget === target && !isCurrentWebDictionaryTarget(target)) clearDictionarySelection();
      });
    }

    window.addEventListener("resize", revalidate, options);
    window.visualViewport?.addEventListener("resize", revalidate, options);
    document.fonts?.addEventListener("loadingdone", revalidate, options);
    document.fonts?.addEventListener("loadingerror", revalidate, options);

    // Observe the containing box for inline links. CSSOM edits that preserve its size have
    // no resize notification and are rechecked on the next available layout or lookup event.
    let box = target.web.root;
    while (box && studyInlineDisplays.has(getComputedStyle(box).display)) box = box.parentElement;
    const observer = box && globalThis.ResizeObserver ? new ResizeObserver(revalidate) : undefined;
    observer?.observe(box);
    stopWebLookupLayoutWatch = () => {
      events.abort();
      observer?.disconnect();
      if (frame !== undefined) cancelAnimationFrame(frame);
    };
  }

  function showWebDictionarySelection(target, segments, visible) {
    if (!Array.isArray(segments) || !segments.length || segments.length > 64) return;
    // An async lookup must not paint text across a new boundary or a moved or replaced node.
    if (!isCurrentWebDictionaryTarget(target)) return;

    const { web } = target;
    const ranges = [];
    let end = 0;
    let actual = "";
    for (const segment of segments) {
      if (!Array.isArray(segment)) return;
      const [start, next] = segment;
      if (!Number.isInteger(start) || !Number.isInteger(next) || start < end || next <= start ||
          next > web.text.length) return;
      actual += web.text.slice(start, next);
      end = next;
      let offset = 0;
      for (const { node, from, to } of web.pieces) {
        const length = to - from;
        const first = Math.max(0, start - offset);
        const last = Math.min(length, next - offset);
        if (first < last) {
          const range = document.createRange();
          range.setStart(node, from + first);
          range.setEnd(node, from + last);
          ranges.push(range);
        }
        offset += length;
        if (offset >= next) break;
      }
    }
    if (actual !== visible) return;
    showWebHighlight(ranges);
    if (ranges.some(range => range.startContainer !== ranges[0].startContainer)) watchWebLookupLayout(target);
    if (globalThis.MutationObserver) {
      dictionaryObserver = new MutationObserver(clearDictionarySelection);
      const observed = new Set();
      for (const { node } of web.pieces) {
        dictionaryObserver.observe(node, { characterData: true });
        for (let ancestor = node.parentElement; ancestor && !observed.has(ancestor); ancestor = ancestor.parentElement) {
          dictionaryObserver.observe(ancestor, { childList: true, attributes: true });
          observed.add(ancestor);
        }
      }
    }
  }

  function captureDictionaryText(node, index) {
    if (node.parentElement?.closest("rt, rp, [aria-hidden='true']")) return undefined;
    const original = node.data;
    if (original.length > 1_048_576) return undefined;
    const graphemes = graphemeSegmentation.segment(original);
    const hit = graphemes.containing(index);
    const first = graphemes.containing(Math.max(0, hit.index - 160));
    const last = graphemes.containing(Math.min(original.length - 1, hit.index + 160));
    return { node, original, from: first.index, to: last.index + last.segment.length, hit: hit.index };
  }

  function excludesText(element, style) {
    return element.isContentEditable || element.matches(studyExcluded) || style.display === "none" ||
      style.opacity === "0" || style.contentVisibility === "hidden";
  }

  function hidesText(style) {
    return style.visibility === "hidden" || style.visibility === "collapse";
  }

  function clipsText(style) {
    return (style.clipPath && style.clipPath !== "none") || (style.clip && style.clip !== "auto");
  }

  function excludesStudyText(element, style) {
    return excludesText(element, style) || hidesText(style) || clipsText(style);
  }

  function transparentText(style) {
    const transparent = color => color === "transparent" || /^rgba\(.*,\s*0\)$/.test(color);
    return transparent(style.color) || transparent(style.webkitTextFillColor);
  }

  function captureWebDictionaryText(node, nodeOffset) {
    // Null rejects the hit. No stitched context lets a visible hit use its own text node.
    if (!node.isConnected || node.getRootNode() !== document || !node.parentElement ||
        nodeOffset >= node.data.length) return null;
    const styles = new Map();
    function styleOf(element) {
      if (!styles.has(element)) styles.set(element, getComputedStyle(element));
      return styles.get(element);
    }
    function excludes(element, style) {
      return excludesText(element, style) || style.userSelect === "none" || style.webkitUserSelect === "none";
    }
    function joins(element, style) {
      if (!element.matches(lookupInline) || element.matches(lookupBoundary) ||
          (style.display !== "inline" && style.display !== "contents" &&
            !(element.localName === "ruby" && style.display === "ruby"))) return false;
      if ((style.transform && style.transform !== "none") ||
          ["absolute", "fixed", "sticky"].includes(style.position)) return false;
      // Generated text can look like a separator without providing a DOM range.
      return ["::before", "::after"].every(pseudo => {
        const content = getComputedStyle(element, pseudo).content;
        return !content || content === "none" || content === "normal" || content === '""';
      });
    }

    const hitStyle = styleOf(node.parentElement);
    if (hidesText(hitStyle) || transparentText(hitStyle)) return null;

    // The nearest link, block or semantic element contains the text run. Check its ancestors
    // for visibility without walking their text or crossing in and out of links.
    let root;
    let mayJoin = node.data.length <= 1_048_576;
    let depth = 0;
    for (let parent = node.parentElement; parent; parent = parent.parentElement) {
      const style = styleOf(parent);
      if (++depth > 48 || excludes(parent, style)) return null;
      // Visible descendants can override an ancestor's visibility, but cannot join across it.
      if (hidesText(style) || clipsText(style)) mayJoin = false;
      if (mayJoin && !root && !joins(parent, style)) root = parent;
    }
    if (!mayJoin || !root) return undefined;

    const measuring = document.createRange();
    const hit = graphemeSegmentation.segment(node.data).containing(nodeOffset).index;

    function edge({ node, from, to }, end) {
      const cluster = graphemeSegmentation.segment(node.data).containing(end ? to - 1 : from);
      measuring.setStart(node, Math.max(from, cluster.index));
      measuring.setEnd(node, Math.min(to, cluster.index + cluster.segment.length));
      return Array.from(measuring.getClientRects()).find(rect => rect.width > 0 && rect.height > 0);
    }

    function hasDisplacedInline(element, tolerance) {
      let shift = 0;
      for (; element && element !== root; element = element.parentElement) {
        const style = styleOf(element);
        if (style.position !== "relative") continue;
        const offsets = [style.top, style.right, style.bottom, style.left];
        shift += Math.max(...offsets.map(value => {
          if (value === "auto") return 0;
          return value?.endsWith("px") ? Math.abs(Number.parseFloat(value)) : Infinity;
        }));
        if (shift > tolerance) return true;
      }
      return false;
    }

    function joinsAcross(first, second) {
      // The word segmenter already sees real whitespace. Measure only seams that could fuse.
      if (!first.node.data[first.to - 1].trim() || !second.node.data[second.from].trim()) return true;
      const firstStyle = styleOf(first.node.parentElement);
      const secondStyle = styleOf(second.node.parentElement);
      const mode = firstStyle.writingMode;
      if (mode !== secondStyle.writingMode) return false;
      const a = edge(first, true);
      const b = edge(second, false);
      if (!a || !b) return false;
      const vertical = /^(vertical|sideways)-/.test(mode);
      const blockStart = vertical ? "left" : "top";
      const blockEnd = vertical ? "right" : "bottom";
      const firstSize = a[blockEnd] - a[blockStart];
      const secondSize = b[blockEnd] - b[blockStart];
      const smaller = Math.min(firstSize, secondSize);
      const overlap = Math.min(a[blockEnd], b[blockEnd]) - Math.max(a[blockStart], b[blockStart]);
      const tolerance = Math.max(1, smaller / 4);
      if (overlap < smaller / 2) {
        // A displaced inline can resemble a new line even though it never wrapped.
        if (hasDisplacedInline(first.node.parentElement, tolerance) ||
            hasDisplacedInline(second.node.parentElement, tolerance)) return false;
        // Allow the next line in the writing mode's block direction. Its inline position resets.
        const lineSize = Math.max(firstSize, secondSize, ...[firstStyle, secondStyle, styleOf(root)]
          .map(style => Number.parseFloat(style.lineHeight) || 0));
        const advance = (b[blockStart] + b[blockEnd] - a[blockStart] - a[blockEnd]) / 2;
        const forward = mode?.endsWith("-rl") ? -advance : advance;
        return forward > 0 && forward <= 2 * lineSize;
      }
      const inlineStart = vertical ? "top" : "left";
      const inlineEnd = vertical ? "bottom" : "right";
      const gap = Math.max(a[inlineStart], b[inlineStart]) - Math.min(a[inlineEnd], b[inlineEnd]);
      return gap <= tolerance;
    }

    function side(backward) {
      const pieces = [];
      let remaining = backward ? 160 : 161;
      let visits = 48;
      const first = backward ? "lastChild" : "firstChild";
      const next = backward ? "previousSibling" : "nextSibling";

      function append(textNode, start, end) {
        if (start === end) return true;
        const text = textNode.data;
        if (text.length > 1_048_576) return false;
        let from = backward ? Math.max(start, end - remaining) : start;
        let to = backward ? end : Math.min(end, start + remaining);
        const complete = from === start && to === end;
        if (!complete) {
          // Do not end the bridge window inside a UTF-16 grapheme.
          const clusters = graphemeSegmentation.segment(text);
          if (from !== start) {
            const cluster = clusters.containing(from);
            if (cluster.index !== from) from = cluster.index + cluster.segment.length;
          } else {
            const cluster = clusters.containing(to - 1);
            if (cluster.index + cluster.segment.length !== to) to = cluster.index;
          }
        }
        if (from < to) {
          if (textNode !== node && text.slice(from, to).trim()) {
            if (transparentText(styleOf(textNode.parentElement))) return false;
            measuring.setStart(textNode, from);
            measuring.setEnd(textNode, to);
            if (!Array.from(measuring.getClientRects()).some(rect => rect.width > 0 && rect.height > 0)) return false;
          }
          pieces.push({ node: textNode, from, to });
          remaining -= to - from;
        }
        return complete;
      }

      function visit(neighbor) {
        if (--visits < 0 || remaining === 0) return false;
        if (neighbor.nodeType === Node.TEXT_NODE) return append(neighbor, 0, neighbor.data.length);
        if (neighbor.nodeType !== Node.ELEMENT_NODE) return true;
        const style = styleOf(neighbor);
        // Native ruby annotations do not interrupt the base text or get highlighted.
        if (neighbor.parentElement.localName === "ruby" &&
            (neighbor.localName === "rt" || neighbor.localName === "rp") &&
            (style.display === "none" || style.display === "ruby-text")) return true;
        if (excludes(neighbor, style) || hidesText(style) || clipsText(style) || !joins(neighbor, style)) return false;
        for (let child = neighbor[first]; child; child = child[next]) {
          if (!visit(child)) return false;
        }
        return true;
      }

      function collect() {
        if (!append(node, backward ? 0 : hit, backward ? hit : node.data.length)) return;
        for (let current = node; current && current !== root; current = current.parentElement) {
          for (let neighbor = current[next]; neighbor; neighbor = neighbor[next]) {
            if (!visit(neighbor)) return;
          }
        }
      }
      collect();
      return backward ? pieces.reverse() : pieces;
    }

    const before = side(true);
    const after = side(false);
    if (!after.length) return undefined;
    if (before.at(-1)?.node === node) after[0].from = before.pop().from;
    const pieces = [...before, ...after];
    const hitPiece = before.length;
    let left = hitPiece;
    let right = hitPiece;
    while (left > 0 && joinsAcross(pieces[left - 1], pieces[left])) left--;
    while (right + 1 < pieces.length && joinsAcross(pieces[right], pieces[right + 1])) right++;
    const captured = pieces.slice(left, right + 1);
    const preceding = pieces.slice(left, hitPiece).reduce((length, { from, to }) => length + to - from, 0);
    const offset = preceding + hit - pieces[hitPiece].from;
    const text = captured.map(({ node, from, to }) => node.data.slice(from, to)).join("");
    return { root, pieces: captured, text, hit: graphemeSegmentation.segment(text).containing(offset).index,
      nodeOffset, nodeHit: hit };
  }

  function captureStudyText({ node, original, hit }) {
    if (node.getRootNode() !== document) return undefined;
    const styles = new Map();
    const styleOf = element => {
      if (!styles.has(element)) styles.set(element, getComputedStyle(element));
      return styles.get(element);
    };
    let block;
    let depth = 0;
    for (let parent = node.parentElement; parent; parent = parent.parentElement) {
      const style = styleOf(parent);
      if (++depth > 48 || excludesStudyText(parent, style)) return undefined;
      if (!block && !studyInlineDisplays.has(style.display)) block = parent;
    }
    if (!block || transparentText(styleOf(node.parentElement))) return undefined;
    const measuring = document.createRange();

    // Walk only nearby siblings in the tapped block. Keep the hit in original UTF-16 coordinates.
    function side(backward) {
      const pieces = [];
      let remaining = 180;
      let visits = 48;
      let cut = false;
      const first = backward ? "lastChild" : "firstChild";
      const next = backward ? "previousSibling" : "nextSibling";

      function append(textNode, text, start, end) {
        if (start === end) return true;
        const from = backward ? Math.max(start, end - remaining) : start;
        const to = backward ? end : Math.min(end, start + remaining);
        const segments = graphemeSegmentation.segment(text);
        const startCluster = segments.containing(from);
        const endCluster = segments.containing(to - 1);
        // Omit a cluster if it would cross the capture limit.
        const safeFrom = startCluster.index === from ? from : startCluster.index + startCluster.segment.length;
        const safeTo = endCluster.index + endCluster.segment.length === to ? to : endCluster.index;
        if (safeFrom < safeTo) {
          let piece = text.slice(safeFrom, safeTo);
          const style = styleOf(textNode.parentElement);
          if (textNode !== node && piece.trim()) {
            if (transparentText(style)) return true;
            measuring.setStart(textNode, safeFrom);
            measuring.setEnd(textNode, safeTo);
            if (!Array.from(measuring.getClientRects()).some(rect => rect.width > 0 && rect.height > 0)) return true;
          }
          if (style.whiteSpace === "normal" || style.whiteSpace === "nowrap") piece = piece.replace(/[\t\n\f\r]/g, " ");
          pieces.push(piece);
          remaining -= piece.length;
        }
        cut = from !== start || to !== end;
        return !cut;
      }

      function visit(neighbor) {
        if (--visits < 0 || remaining === 0) {
          cut = true;
          return false;
        }
        if (neighbor.nodeType === Node.TEXT_NODE) {
          if (neighbor.length <= 1_048_576) return append(neighbor, neighbor.data, 0, neighbor.length);
          cut = true;
          return false;
        }
        if (neighbor.nodeType !== Node.ELEMENT_NODE) return true;
        const style = styleOf(neighbor);
        if (excludesStudyText(neighbor, style)) return true;
        if (neighbor.localName === "br" || !studyInlineDisplays.has(style.display)) return false;
        for (let child = neighbor[first]; child; child = child[next]) {
          if (!visit(child)) return false;
        }
        return true;
      }

      function collect() {
        if (!append(node, original, backward ? 0 : hit, backward ? hit : original.length)) return;
        if (block === document.body || block === document.documentElement) return;
        for (let current = node; current && current !== block; current = current.parentElement) {
          for (let neighbor = current[next]; neighbor; neighbor = neighbor[next]) {
            if (!visit(neighbor)) return;
          }
        }
      }

      collect();
      if (backward) pieces.reverse();
      return { text: pieces.join(""), cut };
    }
    const before = side(true);
    const after = side(false);
    if (after.text) return { text: before.text + after.text, offset: before.text.length,
      leadingCut: before.cut, trailingCut: after.cut };
    return undefined;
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
          const glyph = Array.from(hit.getClientRects()).find(rect =>
            rect.left <= event.clientX && event.clientX <= rect.right &&
            rect.top <= event.clientY && event.clientY <= rect.bottom
          );
          if (glyph) {
            const web = !usesNativePublicationTap && !usesEPUBLookupOverlay && node.getRootNode?.() === document;
            const context = web ? captureWebDictionaryText(node, index) : undefined;
            if (context === null) return { candidates: [] };
            // A caret can snap to a clipped child even when only its enclosing link was hit.
            if (web && !context && !node.parentElement.contains(document.elementFromPoint(event.clientX, event.clientY))) {
              return { candidates: [] };
            }
            const start = Math.max(0, index - 160);
            const segment = context?.text ?? text.slice(start, index + 161);
            const offset = context?.hit ?? index - start;
            const candidates = wordCandidates(segment, offset);
            if (candidates.length) {
              const japanese = context ? japaneseContext(segment, offset) : japaneseContext(text, index);
              const capture = context ? { node, original: text, hit: context.nodeHit, web: context }
                : captureDictionaryText(node, index);
              const lookup = { candidates, capture };
              const anchor = lookupAnchor(glyph);
              if (anchor) lookup.anchor = anchor;
              if (japanese) lookup.japanese = japanese;
              else if (/^\p{Script=Latin}/u.test(candidates[0])) lookup.latin = { text: segment, offset };
              return lookup;
            }
          }
        }
      }
    }
    if (!link) return { candidates: [] };
    const label = (link.getAttribute("aria-label") || link.textContent || "").trim().slice(0, 128);
    return { candidates: label ? [...new Set([label, ...wordCandidates(label, 0)])] : [] };
  }

  function reportLookup(event, target, link, deferForDoubleTap = false, publicationSource) {
    cancelDeferredLookup();
    const pointBased = event.type !== "click" || event.detail !== 0;
    const { capture, ...lookup } = candidatesAt(event, target, link, pointBased);
    const y = pointBased ? event.clientY : target.getBoundingClientRect().top;
    const message = lookup.candidates.length
      ? { kind: "lookup", ...lookup, upperHalf: y <= window.innerHeight / 2 }
      : { kind: "dismiss" };
    if (publicationSource) {
      const time = performance.now();
      const sameTap = lastPublicationTap?.source !== publicationSource && lastPublicationTap?.target === target &&
        time - lastPublicationTap.time <= compatibilityWindow && distance(event, lastPublicationTap) <= tapSlop;
      if (sameTap && (lastPublicationTap.found || !lookup.candidates.length)) return;
      lastPublicationTap = { source: publicationSource, target, time, x: event.clientX, y: event.clientY,
        found: lookup.candidates.length > 0 };
    }
    dictionaryTarget = undefined;
    clearDictionarySelection();
    if (message.kind === "lookup" && capture) {
      const unit = String(++dictionarySerial);
      dictionaryTarget = { ...capture, unit };
      message.dictionaryContext = capture.web
        ? { unit, text: capture.web.text, offset: capture.web.hit, start: 0 }
        : { unit, text: capture.original.slice(capture.from, capture.to),
          offset: capture.hit - capture.from, start: capture.from };
      if (allowsStudyContext) {
        const context = captureStudyText(capture);
        if (context) message.studyContext = context;
      }
    }
    if (deferForDoubleTap) {
      // Mount the native dictionary card once the second tap has had a chance to arrive.
      deferredLookup = setTimeout(() => send(message), doubleTapInterval);
    } else {
      send(message);
    }
  }

  function cancelDeferredLookup() {
    clearTimeout(deferredLookup);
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

    cancelDeferredLookup();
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
      activateTouchLink(tap.link, tap.target, event.clientX, event.clientY);
    } else if (!tap.link || !recentlyActivated(tap.link)) {
      reportLookup(event, tap.target, tap.link, Boolean(tap.link && usesNativeDoubleTap),
        !tap.link && usesNativePublicationTap ? "dom" : undefined);
    }
  }, { passive: true });

  function recentlyActivated(link) {
    return lastLinkActivation?.link === link && performance.now() - lastLinkActivation.time <= doubleTapInterval;
  }

  function beginLinkActivation(link) {
    cancelDeferredLookup();
    pendingLinkTap = null;
    if (recentlyActivated(link)) return false;
    lastLinkActivation = { link, time: performance.now() };
    send({ kind: "dismiss" });
    return true;
  }

  function activateTouchLink(link, target, clientX, clientY) {
    if (!beginLinkActivation(link)) return;
    target.dispatchEvent(new MouseEvent("click", {
      bubbles: true, cancelable: true, composed: true, view: window, detail: 1, clientX, clientY,
    }));
  }

  function elementHit(point) {
    if (!point || !Number.isFinite(point.x) || !Number.isFinite(point.y) ||
        point.x < 0 || point.x > 1 || point.y < 0 || point.y > 1) return null;
    const viewport = window.visualViewport;
    const clientX = (viewport?.offsetLeft ?? 0) + point.x * (viewport?.width ?? window.innerWidth);
    const clientY = (viewport?.offsetTop ?? 0) + point.y * (viewport?.height ?? window.innerHeight);
    let target = document.elementFromPoint(clientX, clientY);
    while (target?.shadowRoot) {
      const child = target.shadowRoot.elementFromPoint(clientX, clientY);
      if (!child || child === target) break;
      target = child;
    }
    return target ? { target, clientX, clientY } : null;
  }

  function linkHit(point) {
    const hit = elementHit(point);
    if (!hit) return null;
    const { target, clientX, clientY } = hit;
    let link;
    for (let scope = target; scope && !link; scope = scope.getRootNode().host) {
      if (scope.isContentEditable || scope.closest(editorSelector)) return null;
      link = scope.closest(linkSelector);
    }
    return link ? { link, target, clientX, clientY } : null;
  }

  // UIKit can confirm the two contacts even when WKWebView omits a DOM tap event.
  globalThis.browlingoFollowDoubleTap = (points, gestureRevision) => {
    if (!reading || !usesNativeDoubleTap || gestureRevision !== revision || points.length !== 2) return;
    const first = linkHit(points[0]);
    const second = linkHit(points[1]);
    const observed = touchTap?.previous ?? pendingLinkTap;
    if (first && second && first.link === second.link &&
        (observed?.source !== "touch" || observed.link === first.link)) {
      activateTouchLink(second.link, second.target, second.clientX, second.clientY);
    }
  };

  // A publication tap still works if WKWebView omits the DOM pointer sequence.
  globalThis.browlingoLookUpPublicationTap = (point, gestureRevision) => {
    if (!reading || !usesNativePublicationTap || gestureRevision !== revision) return;
    const hit = elementHit(point);
    if (!hit) return;
    for (let scope = hit.target; scope; scope = scope.getRootNode().host) {
      if (scope.isContentEditable || scope.closest(linkSelector) || scope.closest(editorSelector) ||
          scope.closest(controlSelector)) return;
    }
    const { target, clientX, clientY } = hit;
    reportLookup({ type: "pointerup", clientX, clientY }, target, null, false, "native");
  };

  function interruptTouch(event) {
    if (!reading || !event.isTrusted) return;
    touchTap = null;
    pendingLinkTap = null;
    cancelDeferredLookup();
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
    if (followsTouch(event, target, link) || (link && recentlyActivated(link))) {
      if (link) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
      return;
    }

    if (link) {
      if (completesLinkTap(link, event.timeStamp, "click", pendingLinkTap)) {
        beginLinkActivation(link);
        return;
      }
      event.preventDefault();
      event.stopImmediatePropagation();
    } else {
      pendingLinkTap = null;
      if (elements.some(isControl)) {
        send({ kind: "dismiss" });
        return;
      }
    }
    reportLookup(event, target, link, Boolean(link && usesNativeDoubleTap && event.detail !== 0));
  }, { capture: true, passive: false });
})();
