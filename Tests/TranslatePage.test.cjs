const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "TranslatePage.js"), "utf8");
const plain = value => JSON.parse(JSON.stringify(value));

function element(localName, children, display = "block") {
  const node = {
    localName, nodeType: 1, isConnected: true, display,
    firstChild: children[0], getAttribute: () => null, hasAttribute: () => false,
    matches: selector => selector.split(",").map(part => part.trim()).includes(localName),
    closest(selector) {
      if (this.matches(selector)) return this;
      return this.parentElement?.closest(selector);
    },
    contains(other) {
      return other === this || Boolean(other.parentElement && this.contains(other.parentElement));
    },
  };
  children.forEach((child, index) => Object.assign(child, {
    parentElement: node, parentNode: node, nextSibling: children[index + 1],
  }));
  return node;
}

function text(data) {
  return {data, nodeType: 3, isConnected: true, get length() { return this.data.length; }};
}

function bridge(entries = [], hostname = "example.test") {
  const listeners = new Map();
  const texts = [];
  const children = entries.map(entry => {
    if (entry.nodeType) return entry;
    const item = typeof entry === "string" ? {text: entry} : entry;
    const node = text(item.text);
    texts.push(node);
    return element(item.exclude ? "button" : "p", [node]);
  });
  const body = element("body", children);
  const document = {
    body, documentElement: {lang: "en"}, designMode: "off",
    addEventListener: (event, listener) => listeners.set(event, listener),
    createRange() {
      let start, end;
      return {
        setStart: (node, offset) => { start = {node, offset}; },
        setEnd: (node, offset) => { end = {node, offset}; },
        toString: () => start.node === end.node ? start.node.data.slice(start.offset, end.offset) : "",
        getClientRects: () => [{}],
      };
    },
  };
  const browser = vm.createContext({
    document, location: {hostname}, performance: {now: () => 1}, Node: {TEXT_NODE: 3, ELEMENT_NODE: 1},
    MutationObserver: class {
      takeRecords() { return []; }
      observe() {}
      disconnect() {}
    },
    window: {getSelection: () => null, matchMedia: () => ({addEventListener() {}})},
    getComputedStyle: node => ({display: node.display, visibility: "visible", opacity: "1"}),
  });
  vm.runInContext(source, browser);
  return {api: browser.browlingoTranslation, document, texts, listeners};
}

test("page capture excludes controls and identifies bounded plain-text segments", () => {
  const {api} = bridge([" A visible phrase. ", {text: "author controls", exclude: true}, "More content"]);
  const capture = plain(api.capture("page", "expected"));
  assert.equal(capture.state, "ready");
  assert.deepEqual(capture.segments, [{id: 0, text: "A visible phrase."}, {id: 1, text: "More content"}]);
  assert.equal(capture.language, "en");
  assert.equal(capture.partial, false);
});

test("a paragraph joins linked and emphasized text, preserving punctuation and normalizing spaces", () => {
  const {api} = bridge([
    element("p", [text("Walk to  "), element("a", [text(" the harbor")], "inline"),
      text(", where "), element("em", [text("boats rest")], "inline"), text(".")]),
    element("blockquote", [text("A separate quote.")]),
  ]);
  assert.deepEqual(plain(api.capture("page", "units").segments), [
    {id: 0, text: "Walk to the harbor, where boats rest."},
    {id: 1, text: "A separate quote."},
  ]);
});

test("an old token, restoration or changed text cannot apply an async response", () => {
  const {api, texts} = bridge(["Old text"]);
  api.capture("page", "old");
  api.capture("page", "new");
  const outputs = [{id: 0, text: "new value"}];
  assert.deepEqual(plain(api.apply("old", outputs, "parallel", "en")), {count: 0, partial: true});
  texts[0].data = "Site updated this";
  assert.deepEqual(plain(api.apply("new", outputs, "parallel", "en")), {count: 0, partial: true});
  api.capture("page", "cancelled");
  api.clear();
  assert.equal(api.apply("cancelled", outputs, "translationOnly", "en").count, 0);
});

test("sampling and capture have caps, selection requires a range, and editable pages are ignored", () => {
  const {api, document} = bridge(Array.from({length: 500}, () => "An available text section."));
  const capture = api.capture("page", "limit");
  assert.ok(capture.sample.length <= 3000);
  assert.equal(capture.segments.length, 320);
  assert.equal(capture.partial, true);
  assert.equal(api.capture("selection", "none").state, "no-selection");
  document.designMode = "on";
  assert.equal(api.samplePage().state, "unavailable");
  assert.equal(api.capture("page", "blocked").state, "unavailable");
});

test("a long paragraph is skipped as a whole while the following paragraph remains available", () => {
  const {api} = bridge([
    element("p", [text("An introduction "), element("strong", [text("a".repeat(4500))], "inline"), text(" with an ending.")]),
    "The following paragraph.",
  ]);
  const capture = plain(api.capture("page", "long"));
  assert.deepEqual(capture.segments, [{id: 0, text: "The following paragraph."}]);
  assert.equal(capture.partial, true);
});

test("protected video origins do not receive translation hooks", () => {
  const {api, listeners} = bridge(["caption"], "m.youtube.com");
  assert.equal(api, undefined);
  assert.equal(listeners.size, 0);
});
