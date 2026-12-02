const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "PageAnalysis.js"), "utf8");
const plain = value => JSON.parse(JSON.stringify(value));
const profile = (...entries) => ({ terms: entries.map(([term, status]) => ({ term, status })) });

function bounds(left, top, right, bottom) {
  return { left, top, right, bottom, width: right - left, height: bottom - top };
}

function text(data, rendered = true, geometry) {
  return {
    nodeType: 3, length: data.length, rendered, geometry,
    substringData(offset, length) { return data.slice(offset, offset + length); },
  };
}

function element(localName, children = [], options = {}) {
  const nodes = children.map(child => typeof child === "string" ? text(child) : child);
  const node = {
    nodeType: 1, localName, firstChild: nodes[0], isConnected: true,
    isContentEditable: Boolean(options.editable),
    matches(selectors) { return selectors.split(", ").some(selector => selector === localName || options.selectors?.includes(selector)); },
    style: {
      display: ["span", "em", "a", "br", "rt", "ruby", "strong"].includes(localName) ? "inline" : "block",
      visibility: "visible", opacity: "1", ...options.style,
    },
    clientLeft: 0, clientTop: 0, clientWidth: options.box?.width ?? 0, clientHeight: options.box?.height ?? 0,
    contains(other) {
      for (let parent = other; parent; parent = parent.parentElement) if (parent === this) return true;
      return false;
    },
    getBoundingClientRect() { return options.box ?? bounds(0, 0, 100, 100); },
  };
  for (let index = 0; index < nodes.length; index++) {
    nodes[index].nextSibling = nodes[index + 1];
    nodes[index].parentElement = node;
  }
  return node;
}

function eventTarget(properties = {}) {
  const listeners = [];
  return Object.assign(properties, {
    listeners,
    addEventListener(type, callback, options) {
      assert.equal(options.passive, true);
      listeners.push({ type, callback, signal: options.signal });
    },
    emit(type, event) {
      for (const item of listeners) {
        if (item.type === type && !item.signal.aborted) item.callback(event);
      }
    },
  });
}

function browser(children, settings = {}) {
  const html = element("html");
  const siteSheets = Object.freeze([Object.freeze({})]);
  let hitTest = () => null;
  let observer;
  const notifications = [];
  const pending = new Map();
  let timer = 0;
  class MutationObserver {
    constructor(callback) { this.callback = callback; this.records = []; }
    observe() { observer = this; }
    disconnect() { if (observer === this) observer = null; this.records = []; }
    takeRecords() { return this.records.splice(0); }
  }
  const body = settings.noBody ? null : element("body", children);
  if (body) body.parentElement = html;
  const document = {
    body, documentElement: html, contentType: settings.contentType ?? "text/html",
    designMode: settings.editing ? "on" : "off",
    get adoptedStyleSheets() { return siteSheets; },
    elementFromPoint(x, y) { return hitTest(x, y); },
    createRange() {
      return {
        setStart(node, offset) { this.startContainer = node; this.startOffset = offset; },
        setEnd(_node, offset) { this.endOffset = offset; },
        getClientRects() {
          return this.startContainer.geometry?.(this.startOffset, this.endOffset) ??
            [bounds(this.startOffset * 4, 0, this.endOffset * 4, 18)];
        },
        getBoundingClientRect() {
          if (!this.startContainer.rendered) return bounds(0, 0, 0, 0);
          const geometry = this.getClientRects();
          return bounds(Math.min(...geometry.map(r => r.left)), Math.min(...geometry.map(r => r.top)),
            Math.max(...geometry.map(r => r.right)), Math.max(...geometry.map(r => r.bottom)));
        },
      };
    },
  };
  const visualViewport = eventTarget({
    width: 100, height: 100, scale: 1, offsetLeft: 0, offsetTop: 0, pageLeft: 0, pageTop: 0,
  });
  const window = eventTarget(settings.noViewport ? {} : { visualViewport });
  window.top = settings.inFrame ? {} : window;
  const context = vm.createContext({
    window, document, Node: { TEXT_NODE: 3, ELEMENT_NODE: 1 }, AbortController,
    MutationObserver: settings.noObserver ? undefined : MutationObserver,
    webkit: settings.nativeBridge ? { messageHandlers: {
      browlingoPageViewport: { postMessage: value => notifications.push(value) },
    } } : undefined,
    setTimeout(callback) {
      pending.set(++timer, callback);
      return timer;
    },
    clearTimeout(id) { pending.delete(id); },
    CSS: { get highlights() { throw new Error("Document CSS registry must stay unused"); } },
    getComputedStyle: node => node.style,
  });
  if (settings.noSegmenter) vm.runInContext("Intl.Segmenter = undefined", context);
  vm.runInContext(source, context);
  return {
    api: context.browlingoPageAnalysis, window, document, visualViewport, siteSheets, notifications,
    flushNativeNotifications() {
      for (const [id, callback] of pending) {
        pending.delete(id);
        callback();
      }
    },
    setHitTest(callback) { hitTest = callback; },
    mutate(deliver = false) {
      assert.ok(observer);
      observer.records.push({});
      if (deliver) observer.callback();
    },
  };
}

test("analysis counts rendered prose, link labels and offscreen document text", () => {
  const { api } = browser([
    element("header", ["Site chrome"]),
    element("nav", ["Back Home"]),
    element("main", [
      element("header", ["Cedar"]),
      element("p", ["Cedar ", element("a", ["trail"]), element("br"), "harbor. 42 😊"]),
      element("p", ["Later"]), // A further block also contributes without a viewport check.
      element("p", ["Not visible"], { style: { display: "none" } }),
      element("p", ["Invisible"], { style: { visibility: "hidden" } }),
      element("p", ["Transparent"], { style: { opacity: "0" } }),
      element("p", ["Deferred"], { style: { contentVisibility: "hidden" } }),
      element("p", ["Hidden from readers"], { selectors: ['[aria-hidden="true" i]'] }),
      element("span", ["A textbox"], { editable: true }),
      element("span", ["No painted text"], { selectors: ["[hidden]"] }),
      element("span", [text("Zero-area", false)]),
      element("span", ["Custom button"], { selectors: ['[role~="button"]'] }),
      element("form", [element("label", ["Field"]), element("input", ["Input"])]),
      element("code", ["doNotCount"]),
      element("iframe", ["Embedded content"]),
    ]),
    element("footer", ["Privacy"]),
  ]);
  const result = plain(api.analyze(profile(["cedar", "known"], ["trail", "learning"], ["harbor", "unlearned"])));
  assert.deepEqual(result, {
    state: "ok", reason: null, truncated: false, counts: { total: 5, known: 2, learning: 1, unlearned: 2, untracked: 1 },
    knownCoverage: 0.4, difficulty: "hard",
  });
  assert.ok(!JSON.stringify(result).includes("Cedar"));
});

test("normalization is deterministic for fullwidth, accents and CJK segments", () => {
  const { api } = browser([element("p", ["ＣＡＦÉ Cafe\u0301 東京 你好世界。 Straße STRASSE"])]);
  const terms = profile(
    ["café", "learning"], ["CAFE\u0301", "known"], ["東京", "learning"], ["世界", "known"], ["Straße", "known"],
  );
  terms.locale = "ja";
  const first = plain(api.analyze(terms));
  assert.deepEqual(first.counts, { total: 7, known: 5, learning: 1, unlearned: 1, untracked: 1 });
  assert.equal(first.knownCoverage, 5 / 7);
  assert.equal(first.difficulty, "moderate");
  terms.terms.reverse();
  assert.deepEqual(plain(api.analyze(terms)), first);
});

test("longest profile phrase supplies numeric boxes across inline text nodes", () => {
  const start = text("Turn ");
  const ending = element("strong", [text("on", true, () => [bounds(20, 0, 28, 18)])]);
  const row = element("p", [start, ending, text(" the light.", true,
    (from, to) => [bounds(28 + 4 * from, 0, 28 + 4 * to, 18)])]);
  const page = browser([row]);
  page.setHitTest(x => x >= 20 && x < 28 ? ending : row);
  const terms = profile(["turn", "known"], ["turn on", "learning"], ["light", "known"]);
  assert.deepEqual(plain(page.api.analyze(terms)).counts, { total: 4, known: 1, learning: 2, unlearned: 1, untracked: 1 });
  assert.equal(page.api.prepareHighlights(terms).indexedRanges, 3);
  const geometry = plain(page.api.highlightGeometry());
  assert.deepEqual(geometry.rects, [[0, 0, 0.2, 0.18, 1], [0.2, 0, 0.08, 0.18, 1], [0.48, 0, 0.2, 0.18, 2]]);
  assert.ok(!JSON.stringify(geometry).includes("Turn"));
});

test("inline word fragments join and boundaries prevent false substring and cross-paragraph matches", () => {
  const { api } = browser([
    element("p", ["ca", element("em", ["t"]), " category"]),
    element("p", ["cat"]),
    element("p", ["nap"]),
    element("p", ["cat", element("br"), "nap"]),
    element("p", [element("ruby", ["東京", element("rt", ["とうきょう"])])]),
  ]);
  const terms = profile(["cat", "known"], ["cat nap", "learning"], ["東京", "known"]);
  assert.deepEqual(plain(api.analyze(terms)).counts, { total: 7, known: 4, learning: 0, unlearned: 3, untracked: 3 });
});

test("coverage and difficulty have stable thresholds and an explicit empty state", () => {
  const page = browser([element("p", ["known known known known known known known unknown unknown learning"])]);
  assert.equal(page.api.analyze(profile(["known", "known"], ["learning", "learning"])).difficulty, "moderate");
  const easy = page.api.analyze(profile(["known", "known"], ["unknown", "known"]));
  assert.equal(easy.knownCoverage, 0.9);
  assert.equal(easy.difficulty, "easy");
  const empty = browser([element("p", ["2026 . 😊"])]).api.analyze(profile());
  assert.deepEqual(plain(empty), {
    state: "empty", reason: null, truncated: false, counts: { total: 0, known: 0, learning: 0, unlearned: 0, untracked: 0 },
    knownCoverage: null, difficulty: null,
  });
});

test("private index replaces the active profile and never registers CSS paint", () => {
  const row = element("p", ["Cedar cedar harbor"]);
  const page = browser([row]);
  page.setHitTest(() => row);
  const first = page.api.prepareHighlights(profile(["cedar", "known"]));
  assert.equal(first.indexedRanges, 2);
  assert.deepEqual(plain(page.api.highlightGeometry().rects).map(box => box[4]), [2, 2]);
  const second = page.api.prepareHighlights(profile(["harbor", "learning"]));
  assert.equal(second.generation, first.generation + 1);
  assert.deepEqual(plain(page.api.highlightGeometry().rects).map(box => box[4]), [1]);
  assert.equal(page.document.adoptedStyleSheets, page.siteSheets);
  const cleared = page.api.clearHighlights();
  assert.equal(cleared.state, "inactive");
  assert.equal(cleared.indexedRanges, 0);
  assert.ok(page.window.listeners.every(listener => listener.signal.aborted));
  assert.deepEqual(plain(page.api.highlightGeometry().rects), []);
});

test("geometry clips nested scrollports, reuses the index on scroll and rejects ordinary occlusion", () => {
  let scroll = 0;
  const node = text("Harbor", true, () => [bounds(-10, 10 - scroll, 30, 30 - scroll)]);
  const row = element("p", [node]);
  const nested = element("div", [row], { style: { overflowX: "auto", overflowY: "auto" }, box: bounds(0, 5, 15, 25) });
  const page = browser([nested]);
  page.setHitTest(() => row);
  const initial = page.api.prepareHighlights(profile(["harbor", "learning"]));
  assert.deepEqual(plain(page.api.highlightGeometry().rects), [[0, 0.1, 0.15, 0.15, 1]]);
  scroll = 20;
  page.window.emit("scroll");
  assert.equal(page.api.highlightStatus().generation, initial.generation);
  assert.equal(page.api.highlightStatus().viewportRevision, 1);
  assert.deepEqual(plain(page.api.highlightGeometry().rects), [[0, 0.05, 0.15, 0.05, 1]]);
  const overlay = element("div");
  page.setHitTest(x => x < 1 ? overlay : row);
  assert.deepEqual(plain(page.api.highlightGeometry().rects), []);
});

test("an inline box can hit its enclosing link at an edge but requires the text owner at the center", () => {
  const owner = element("strong", [text("cedar", true, () => [bounds(20, 10, 40, 30)])]);
  const anchor = element("a", [owner]);
  const page = browser([element("p", [anchor])]);
  const input = profile(["cedar", "known"]);
  page.setHitTest(x => x > 39 ? anchor : owner);
  assert.equal(page.api.prepareHighlights(input).indexedRanges, 1);
  assert.deepEqual(plain(page.api.highlightGeometry().rects), [[0.2, 0.1, 0.2, 0.2, 2]]);
  page.setHitTest(() => anchor);
  assert.deepEqual(plain(page.api.highlightGeometry().rects), []);
});

test("viewport changes, complex layout and stale DOM are handled conservatively", () => {
  const node = text("cedar", true, () => [bounds(10, 20, 40, 30)]);
  const row = element("p", [node]);
  const page = browser([row]);
  page.setHitTest(() => row);
  const terms = profile(["cedar", "unlearned"]);
  const ready = page.api.prepareHighlights(terms);
  page.visualViewport.pageTop = 400;
  page.visualViewport.emit("scroll");
  let result = page.api.highlightGeometry();
  assert.equal(result.viewport.pageTop, 400);
  assert.deepEqual(plain(result.rects), [[0.1, 0.2, 0.3, 0.1, 0]]);
  row.style.transform = "rotate(5deg)";
  assert.equal(page.api.highlightGeometry().limited, true);
  assert.deepEqual(plain(page.api.highlightGeometry().rects), []);
  row.style.transform = "none";
  page.visualViewport.scale = 2;
  result = page.api.highlightGeometry();
  assert.equal(result.state, "unsupported");
  assert.equal(result.reason, "zoomed-or-offset-viewport");
  assert.equal(result.viewport, null);
  page.visualViewport.scale = 1;
  page.visualViewport.offsetTop = 30;
  assert.equal(page.api.highlightGeometry().reason, "zoomed-or-offset-viewport");
  page.visualViewport.offsetTop = 0;
  page.mutate(); // Also catches mutation records queued before the callback is delivered.
  assert.equal(page.api.highlightGeometry().state, "stale");
  assert.equal(page.api.highlightStatus().reason, "document-changed");
  assert.equal(page.api.highlightStatus().indexedRanges, 0);
  assert.equal(page.api.prepareHighlights(terms).generation, ready.generation + 1);
  page.mutate(true);
  assert.equal(page.api.highlightStatus().state, "stale");
});

test("the private native bridge coalesces viewport invalidation without sending content or coordinates", () => {
  const page = browser([element("p", ["cedar"])], {nativeBridge: true});
  const terms = profile(["cedar", "known"]);
  page.api.prepareHighlights(terms);
  page.window.emit("scroll", {isTrusted: false});
  page.flushNativeNotifications();
  assert.deepEqual(page.notifications, []);
  page.window.emit("scroll", {isTrusted: true});
  page.visualViewport.emit("resize", {isTrusted: true});
  assert.equal(page.api.highlightStatus().viewportRevision, 2);
  page.flushNativeNotifications();
  assert.deepEqual(page.notifications, ["invalidate"]);
  page.window.emit("scroll", {isTrusted: true});
  page.mutate(true);
  page.flushNativeNotifications();
  assert.deepEqual(page.notifications, ["invalidate", "invalidate"]);
  assert.equal(page.api.highlightStatus().state, "stale");
});

test("unsupported engines, documents and invalid profile payloads return explicit states", () => {
  const sample = [element("p", ["cedar"])];
  assert.equal(browser(sample, { noBody: true }).api.analyze(profile()).reason, "no-html-body");
  assert.equal(browser(sample, { contentType: "application/pdf" }).api.analyze(profile()).state, "unsupported");
  assert.equal(browser(sample, { inFrame: true }).api.analyze(profile()).reason, "not-main-frame");
  assert.equal(browser(sample, { editing: true }).api.analyze(profile()).reason, "editing-document");
  assert.equal(browser(sample, { noSegmenter: true }).api.analyze(profile()).reason, "no-word-segmenter");
  const noViewport = browser(sample, { noViewport: true }).api;
  assert.equal(noViewport.analyze(profile()).state, "ok");
  assert.equal(noViewport.prepareHighlights(profile()).reason, "no-visual-viewport");
  assert.equal(browser(sample, { noObserver: true }).api.prepareHighlights(profile()).reason, "no-geometry-observer");
  const { api } = browser(sample);
  assert.equal(api.analyze({ locale: "a_b", terms: [] }).reason, "invalid-locale");
  assert.equal(api.analyze({ terms: [{ term: "cedar", status: "__proto__" }] }).reason, "invalid-profile");
  assert.equal(api.analyze({ terms: Array(8001).fill({ term: "cedar", status: "known" }) }).reason, "profile-limit");
  assert.equal(api.prepareHighlights(profile(["cedar", "known"])).indexedRanges, 1);
  assert.equal(api.prepareHighlights({}).state, "invalid");
  assert.equal(api.highlightGeometry().indexedRanges, 0);
});

test("analysis and highlight budgets report truncation and retain bounded results", () => {
  const words = element("p", [text("a ".repeat(16000), true, () => [bounds(5, 5, 10, 10)])]);
  const browserPage = browser([words]);
  browserPage.setHitTest(() => words);
  const terms = profile(["a", "known"]);
  const analysis = browserPage.api.analyze(terms);
  assert.equal(analysis.counts.total, 15000);
  assert.equal(analysis.truncated, true);
  const prepared = browserPage.api.prepareHighlights(terms);
  assert.equal(prepared.indexedRanges, 2000);
  assert.equal(prepared.truncated, true);
  const result = browserPage.api.highlightGeometry();
  assert.equal(result.rects.length, 240);
  assert.equal(result.truncated, true);
  assert.equal(browserPage.api.prepareHighlights(profile()).indexedRanges, 0);
  assert.equal(browserPage.api.clearHighlights().truncated, false);

  let deep = element("span", ["unreachable"]);
  for (let index = 0; index < 70; index++) deep = element("span", [deep]);
  assert.equal(browser([deep, element("p", ["visible"])]).api.analyze(profile()).truncated, true);
  assert.equal(browser([element("p", [" ".repeat(150000)])]).api.analyze(profile()).truncated, true);
});

test("leaves YouTube-family documents alone before installing any browser hooks", () => {
  for (const hostname of ["www.youtube.com", "M.YouTube.com.", "youtu.be", "www.youtube-nocookie.com"]) {
    // No DOM stub is supplied: installing any observer or tap hook would throw.
    const context = vm.createContext({ location: { hostname } });
    vm.runInContext(source, context);
    assert.equal(context.browlingoPageAnalysis, undefined);
  }
});
