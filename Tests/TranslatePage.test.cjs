const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "TranslatePage.js"), "utf8");
const plain = value => JSON.parse(JSON.stringify(value));

function bridge(entries = [], hostname = "example.test") {
  const listeners = new Map();
  const texts = entries.map(entry => {
    const item = typeof entry === "string" ? {text: entry} : entry;
    const parent = {closest: () => item.exclude ?? null};
    return {data: item.text, length: item.text.length, nodeType: 3, isConnected: true,
            parentElement: parent, parentNode: parent};
  });
  const body = {nodeType: 1};
  const document = {
    body, documentElement: {lang: "en"}, designMode: "off",
    addEventListener: (event, listener) => listeners.set(event, listener),
    createTreeWalker: () => {
      let index = 0;
      return {nextNode: () => texts[index++] ?? null};
    },
    createRange: () => ({selectNodeContents() {}, getClientRects: () => [{}]}),
  };
  const browser = vm.createContext({
    document, location: {hostname}, performance: {now: () => 1}, Node: {TEXT_NODE: 3},
    NodeFilter: {SHOW_TEXT: 4}, window: {getSelection: () => null},
    getComputedStyle: () => ({display: "block", visibility: "visible", opacity: "1"}),
  });
  vm.runInContext(source, browser);
  return {api: browser.browlingoTranslation, document, texts, listeners};
}

test("page capture excludes controls and identifies bounded plain-text segments", () => {
  const {api} = bridge([" A visible phrase. ", {text: "author controls", exclude: {}}, "More content"]);
  const capture = plain(api.capture("page", "expected"));
  assert.equal(capture.state, "ready");
  assert.deepEqual(capture.segments, [{id: 0, text: "A visible phrase."}, {id: 1, text: "More content"}]);
  assert.equal(capture.language, "en");
  assert.equal(capture.partial, false);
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

test("protected video origins do not receive translation hooks", () => {
  const {api, listeners} = bridge(["caption"], "m.youtube.com");
  assert.equal(api, undefined);
  assert.equal(listeners.size, 0);
});
