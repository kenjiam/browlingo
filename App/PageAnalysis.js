(() => {
  "use strict";
  const pageHost = globalThis.location?.hostname?.toLowerCase().replace(/\.+$/, "") ?? "";
  if (/^(?:[^.]+\.)*(?:youtube\.com|youtube-nocookie\.com|youtu\.be)$/.test(pageHost)) return;

  if (Object.hasOwn(globalThis, "browlingoPageAnalysis")) return;

  // Use one main-frame-only WKContentWorld. analyze and prepareHighlights accept
  // {terms: [{term, status}], locale?}. The geometry path has no page-side paint.
  // Coverage counts rendered lexical occurrences throughout the scrollable
  // document, including repetitions. Untracked terms count as unlearned.
  // Difficulty uses (known + learning / 2) / total: easy >= .90, moderate >= .70.
  // Empty pages return null for knownCoverage and difficulty.
  //
  // Prepare once per profile/document. Poll highlightStatus during an enabled
  // session. Viewport changes can use highlightGeometry without reindexing;
  // a stale index requires prepare again. Clear on disable or profile change.
  // Geometry returns normalized [x,y,width,height,statusCode] rectangles.
  // Codes: 0 unlearned, 1 learning, 2 known. Render only in a native,
  // non-hit-testing overlay clipped to the measured WebView content viewport.
  // Zoomed/displaced viewports return no geometry; transforms and nonrectangular
  // clipping can omit boxes. Hit testing cannot see pointer-transparent paint.
  // A DOM mutation invalidates text ranges; scroll/resize just remeasure them.
  // Paint-only effects without those signals may need an explicit refresh.
  const limits = Object.freeze({
    nodes: 12000, depth: 64, characters: 120000, tokens: 15000,
    ranges: 2000, rects: 240, fragments: 1500, terms: 8000,
    profileCharacters: 240000, termLength: 256, phraseWords: 12,
  });
  const states = ["unlearned", "learning", "known"];
  const letters = /\p{L}/u;
  const excluded = [
    "nav", "aside", "footer", "form", "button", "input", "textarea", "select", "option", "label",
    "summary", "pre", "code", "script", "style", "template", "noscript", "iframe", "object",
    "embed", "svg", "math", "audio", "video", "canvas", "rt", "rp", "[hidden]", "[inert]",
    '[aria-hidden="true" i]', '[role~="navigation"]', '[role~="complementary"]', '[role~="banner"]',
    '[role~="contentinfo"]', '[role~="dialog"]', '[role~="menu"]', '[role~="menubar"]',
    '[role~="button"]', '[role~="textbox"]', '[role~="combobox"]', '[role~="listbox"]',
    '[role~="slider"]', '[role~="spinbutton"]', '[role~="switch"]', '[role~="tablist"]',
  ].join(", ");
  const inlineDisplays = new Set(["inline", "contents", "ruby", "ruby-base"]);
  const readingLandmarks = 'main, article, [role~="main"], [role~="article"]';
  let generation = 0;
  let viewportRevision = 0;
  let index = null;
  let indexState = "inactive";
  let indexReason = null;

  function normalize(text) {
    return text.normalize("NFKC").toLowerCase().replace(/ß/gu, "ss").replace(/ς/gu, "σ")
      .replace(/’/gu, "'").replace(/\s+/gu, " ").trim();
  }

  function analysisUnsupported() {
    if (window.top !== window) return "not-main-frame";
    if (!document.body || !["text/html", "application/xhtml+xml"].includes(document.contentType)) {
      return "no-html-body";
    }
    if (document.designMode === "on") return "editing-document";
    if (typeof Intl.Segmenter !== "function") return "no-word-segmenter";
    return null;
  }

  function readProfile(input) {
    if (!input || !Array.isArray(input.terms) ||
        (input.locale !== undefined && (typeof input.locale !== "string" || input.locale.length > 64))) {
      return { reason: "invalid-profile" };
    }
    if (input.terms.length > limits.terms) return { reason: "profile-limit" };

    let segmenter;
    try {
      segmenter = new Intl.Segmenter(input.locale ?? "en", { granularity: "word" });
    } catch (error) {
      if (error instanceof RangeError) return { reason: "invalid-locale" };
      throw error;
    }
    const terms = new Map();
    const phraseStarts = new Set();
    let size = 0;
    for (const entry of input.terms) {
      if (!entry || typeof entry.term !== "string" || !states.includes(entry.status)) {
        return { reason: "invalid-profile" };
      }
      size += entry.term.length;
      if (entry.term.length > limits.termLength || size > limits.profileCharacters) {
        return { reason: "profile-limit" };
      }
      const key = normalize(entry.term);
      if (!letters.test(key)) continue;
      const rank = states.indexOf(entry.status);
      terms.set(key, Math.max(rank, terms.get(key) ?? -1));
      const first = segmenter.segment(key).containing(0);
      if (first?.isWordLike && first.segment.length < key.length) phraseStarts.add(normalize(first.segment));
    }
    return { terms, phraseStarts, segmenter };
  }

  function matchWords(text, words, index, profile) {
    const word = words[index];
    let endIndex = index;
    let rank = profile.terms.get(word.key);
    if (profile.phraseStarts.has(word.key)) {
      for (let next = index + 1; next < Math.min(words.length, index + limits.phraseWords); next++) {
        if (words[next].end - word.start > limits.termLength) break;
        const candidate = profile.terms.get(normalize(text.slice(word.start, words[next].end)));
        if (candidate === undefined) continue;
        endIndex = next;
        rank = candidate;
      }
    }
    return { endIndex, rank };
  }

  function emptyCounts() {
    return { total: 0, known: 0, learning: 0, unlearned: 0, untracked: 0 };
  }

  function hidden(style) {
    return style.display === "none" || style.visibility === "hidden" || style.visibility === "collapse" ||
      Number(style.opacity) === 0 || style.contentVisibility === "hidden";
  }

  function scan(profile, onMatch) {
    const counts = emptyCounts();
    const measuringRange = document.createRange();
    let nodes = 0;
    let characters = 0;
    let truncated = false;
    let stopped = false;
    let pieces = [];
    let length = 0;

    function flush(cut = false) {
      if (!length) return;
      const text = pieces.map(piece => piece.text).join("");
      const words = [];
      for (const part of profile.segmenter.segment(text)) {
        if (!part.isWordLike || !letters.test(part.segment)) continue;
        const end = part.index + part.segment.length;
        if (cut && end === text.length) break;
        if (counts.total + words.length === limits.tokens) {
          stopped = truncated = true;
          break;
        }
        words.push({ start: part.index, end, key: normalize(part.segment) });
      }
      let pieceIndex = 0;
      function boundary(offset, isEnd) {
        while (pieceIndex + 1 < pieces.length &&
            (isEnd ? pieces[pieceIndex].end < offset : pieces[pieceIndex].end <= offset)) pieceIndex++;
        const piece = pieces[pieceIndex];
        return { index: pieceIndex, offset: offset - (piece.end - piece.text.length) };
      }
      for (let index = 0; index < words.length;) {
        const { endIndex, rank } = matchWords(text, words, index, profile);
        const amount = endIndex - index + 1;
        const status = states[rank] ?? "unlearned";
        counts.total += amount;
        counts[status] += amount;
        if (rank === undefined) counts.untracked += amount;
        else if (onMatch) {
          const start = boundary(words[index].start, false);
          const end = boundary(words[endIndex].end, true);
          onMatch(rank, pieces, start, end);
        }
        index = endIndex + 1;
      }
      pieces = [];
      length = 0;
    }

    function textNode(node) {
      if (!node.length) return;
      const remaining = limits.characters - characters;
      if (!remaining) {
        flush(true);
        stopped = truncated = true;
        return;
      }
      const amount = Math.min(node.length, remaining);
      characters += amount;
      const text = node.substringData(0, amount);
      const cut = amount < node.length;
      if (text.trim()) {
        measuringRange.setStart(node, 0);
        measuringRange.setEnd(node, amount);
        const rect = measuringRange.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) {
          flush();
          if (cut) stopped = truncated = true;
          return;
        }
      }
      length += text.length;
      pieces.push({ node, text, end: length });
      if (cut) {
        flush(true);
        stopped = truncated = true;
      }
    }

    function walk(node, depth, inReadingLandmark) {
      if (stopped) return;
      if (++nodes > limits.nodes) {
        flush(true);
        stopped = truncated = true;
        return;
      }
      if (depth > limits.depth) {
        flush(true);
        truncated = true;
        return;
      }
      if (node.nodeType === Node.TEXT_NODE) {
        textNode(node);
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      if (node.isContentEditable || node.localName === "br" || node.matches(excluded) ||
          (!inReadingLandmark && node.localName === "header")) {
        flush();
        return;
      }
      const style = getComputedStyle(node);
      if (hidden(style)) {
        flush();
        return;
      }
      const block = !inlineDisplays.has(style.display);
      if (block) flush();
      const landmark = inReadingLandmark || node.matches(readingLandmarks);
      for (let child = node.firstChild; child && !stopped; child = child.nextSibling) {
        walk(child, depth + 1, landmark);
      }
      if (block) flush();
    }

    if (!hidden(getComputedStyle(document.documentElement))) walk(document.body, 0, false);
    flush();
    return { counts, truncated };
  }

  function analyze(input) {
    const reason = analysisUnsupported();
    if (reason) return analysisResult("unsupported", reason);
    const profile = readProfile(input);
    if (profile.reason) return analysisResult("invalid", profile.reason);
    const { counts, truncated } = scan(profile);
    return analysisResult(counts.total ? "ok" : "empty", null, counts, truncated);
  }

  function analysisResult(state, reason, counts = emptyCounts(), truncated = false) {
    const knownCoverage = counts.total ? counts.known / counts.total : null;
    const weighted = counts.total ? (counts.known + counts.learning / 2) / counts.total : null;
    const difficulty = weighted === null ? null : weighted >= 0.9 ? "easy" : weighted >= 0.7 ? "moderate" : "hard";
    return { state, reason, counts, truncated, knownCoverage, difficulty };
  }

  function discardIndex() {
    if (!index) return;
    if (index.notification !== undefined) clearTimeout(index.notification);
    index.events.abort();
    index.mutations.disconnect();
    index.resize?.disconnect();
    index = null;
  }

  function invalidate(current) {
    if (index !== current) return;
    discardIndex();
    indexState = "stale";
    indexReason = "document-changed";
    nativeViewportBridge()?.postMessage("invalidate");
  }

  function nativeViewportBridge() {
    return globalThis.webkit?.messageHandlers?.browlingoPageViewport;
  }

  function notifyViewport(current) {
    const bridge = nativeViewportBridge();
    if (!bridge || current.notification !== undefined) return;
    current.notification = setTimeout(() => {
      current.notification = undefined;
      if (index === current) bridge.postMessage("invalidate");
    }, 40);
  }

  function highlightStatus() {
    if (index && index.mutations.takeRecords().length) invalidate(index);
    return {
      state: indexState, reason: indexReason, generation, viewportRevision,
      indexedRanges: index?.ranges.length ?? 0, truncated: index?.truncated ?? false,
    };
  }

  function clearHighlights() {
    discardIndex();
    generation++;
    viewportRevision = 0;
    indexState = "inactive";
    indexReason = null;
    return highlightStatus();
  }

  function prepareHighlights(input) {
    clearHighlights();
    const reason = analysisUnsupported() ||
      (!window.visualViewport ? "no-visual-viewport" : null) ||
      (typeof MutationObserver !== "function" || typeof AbortController !== "function" ||
       typeof document.elementFromPoint !== "function" ? "no-geometry-observer" : null);
    if (reason) {
      indexState = "unsupported";
      indexReason = reason;
      return highlightStatus();
    }
    const profile = readProfile(input);
    if (profile.reason) {
      indexState = "invalid";
      indexReason = profile.reason;
      return highlightStatus();
    }

    const ranges = [];
    let rangeLimit = false;
    if (profile.terms.size) {
      const result = scan(profile, (code, pieces, start, end) => {
        for (let i = start.index; i <= end.index; i++) {
          const piece = pieces[i];
          const from = i === start.index ? start.offset : 0;
          const to = i === end.index ? end.offset : piece.text.length;
          if (from === to || !piece.text.slice(from, to).trim()) continue;
          if (ranges.length === limits.ranges) {
            rangeLimit = true;
            return;
          }
          // One text node per range avoids duplicate inline element boxes.
          const range = document.createRange();
          range.setStart(piece.node, from);
          range.setEnd(piece.node, to);
          ranges.push({ range, code });
        }
      });
      rangeLimit ||= result.truncated;
    }

    const events = new AbortController();
    const current = {
      ranges, truncated: rangeLimit, events, mutations: new MutationObserver(() => invalidate(current)),
    };
    index = current;
    indexState = "ok";
    current.mutations.observe(document, { subtree: true, childList: true, characterData: true, attributes: true });
    const viewportChanged = event => {
      if (index === current && event?.isTrusted !== false) {
        viewportRevision++;
        notifyViewport(current);
      }
    };
    const subscription = { passive: true, signal: events.signal };
    window.addEventListener("scroll", viewportChanged, { ...subscription, capture: true });
    window.addEventListener("load", viewportChanged, { ...subscription, capture: true });
    window.addEventListener("resize", viewportChanged, subscription);
    window.visualViewport.addEventListener("scroll", viewportChanged, subscription);
    window.visualViewport.addEventListener("resize", viewportChanged, subscription);
    document.fonts?.addEventListener("loadingdone", viewportChanged, subscription);
    if (typeof ResizeObserver === "function") {
      current.resize = new ResizeObserver(viewportChanged);
      current.resize.observe(document.documentElement);
      current.resize.observe(document.body);
    }
    return highlightStatus();
  }

  function measureViewport() {
    const view = window.visualViewport;
    if (!view) return { reason: "no-visual-viewport" };
    const { width, height, scale, offsetLeft, offsetTop, pageLeft, pageTop } = view;
    if (![width, height, scale, offsetLeft, offsetTop, pageLeft, pageTop].every(Number.isFinite) ||
        width <= 0 || height <= 0 || scale <= 0) return { reason: "invalid-viewport" };
    // Hide during zoom or displacement until native WKWebView alignment is verified.
    if (Math.abs(scale - 1) > 0.005 || Math.abs(offsetLeft) > 0.5 || Math.abs(offsetTop) > 0.5) {
      return { reason: "zoomed-or-offset-viewport" };
    }
    return { viewport: { width, height, scale, pageLeft, pageTop } };
  }

  function intersect(rect, clip) {
    const left = Math.max(rect.left, clip.left);
    const top = Math.max(rect.top, clip.top);
    const right = Math.min(rect.right, clip.right);
    const bottom = Math.min(rect.bottom, clip.bottom);
    return right > left && bottom > top ? { left, top, right, bottom } : null;
  }

  function clipsOverflow(value) {
    return value === "hidden" || value === "clip" || value === "scroll" || value === "auto";
  }

  function hasComplexPaint(style) {
    return [style.transform, style.translate, style.rotate, style.scale, style.perspective,
      style.clipPath, style.maskImage, style.webkitMaskImage, style.filter]
      .some(value => value && value !== "none") || (style.clip && style.clip !== "auto");
  }

  function clippingFor(element, viewport, placements) {
    if (!element) return { clip: viewport, hit: null };
    if (placements.has(element)) return placements.get(element);
    const ancestor = clippingFor(element.parentElement, viewport, placements);
    const style = getComputedStyle(element);
    let result = null;
    if (ancestor && !hidden(style) && !hasComplexPaint(style)) {
      let clip = ancestor.clip;
      const boxExists = style.display !== "contents";
      if (clip && boxExists && element !== document.body && element !== document.documentElement) {
        const containedPaint = style.contain?.split(" ").some(part => ["paint", "strict", "content"].includes(part));
        const clipX = containedPaint || clipsOverflow(style.overflowX);
        const clipY = containedPaint || clipsOverflow(style.overflowY);
        if (clipX || clipY) {
          const box = element.getBoundingClientRect();
          const left = box.left + element.clientLeft;
          const top = box.top + element.clientTop;
          clip = intersect(clip, {
            left: clipX ? left : viewport.left, right: clipX ? left + element.clientWidth : viewport.right,
            top: clipY ? top : viewport.top, bottom: clipY ? top + element.clientHeight : viewport.bottom,
          });
        }
      }
      result = { clip, hit: boxExists ? element : ancestor.hit };
    }
    placements.set(element, result);
    return result;
  }

  function topmostAtSamples(rect, expected) {
    const { left, top, right, bottom } = rect;
    const dx = Math.min(0.5, (right - left) / 4);
    const dy = Math.min(0.5, (bottom - top) / 4);
    const samples = [
      [(left + right) / 2, (top + bottom) / 2],
      [left + dx, top + dy], [right - dx, top + dy], [left + dx, bottom - dy], [right - dx, bottom - dy],
    ];
    return samples.every(([x, y], index) => {
      const hit = document.elementFromPoint(x, y);
      if (hit === expected) return true;
      // At an inline text box edge WebKit can report the enclosing anchor.
      return index > 0 && hit && hit !== document.body && hit !== document.documentElement && hit.contains(expected);
    });
  }

  function highlightGeometry() {
    const status = highlightStatus();
    const result = { ...status, viewport: null, rects: [], limited: false };
    if (status.state !== "ok") return result;
    const measured = measureViewport();
    if (measured.reason) return { ...result, state: "unsupported", reason: measured.reason };
    const { width, height } = measured.viewport;
    result.viewport = measured.viewport;
    const viewport = { left: 0, top: 0, right: width, bottom: height };
    const placements = new WeakMap();
    let inspected = 0;
    for (const { range, code } of index.ranges) {
      const parent = range.startContainer.parentElement;
      if (!parent?.isConnected || range.collapsed || !intersect(range.getBoundingClientRect(), viewport)) continue;
      const placement = clippingFor(parent, viewport, placements);
      if (!placement) {
        result.limited = true;
        continue;
      }
      if (!placement.clip || !placement.hit) continue;
      for (const fragment of range.getClientRects()) {
        if (++inspected > limits.fragments) {
          result.truncated = true;
          return result;
        }
        const clip = intersect(fragment, placement.clip);
        if (!clip || !topmostAtSamples(clip, placement.hit)) continue;
        if (result.rects.length === limits.rects) {
          result.truncated = true;
          return result;
        }
        result.rects.push([clip.left / width, clip.top / height,
          (clip.right - clip.left) / width, (clip.bottom - clip.top) / height, code]);
      }
    }
    return result;
  }

  Object.defineProperty(globalThis, "browlingoPageAnalysis", {
    value: Object.freeze({ analyze, prepareHighlights, highlightStatus, highlightGeometry, clearHighlights }),
  });
})();
