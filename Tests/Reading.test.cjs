const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "Reading.js"), "utf8");

function reader() {
  let onClick;
  let clock = 0;
  let currentText;
  let currentOffset = 0;
  const messages = [];

  class Element {
    constructor(link = null) { this.link = link; }
    closest(selector) { return selector.includes("a[href]") ? this.link : null; }
    getAttribute() { return null; }
  }
  class Stylesheet { replaceSync() {} }
  const document = {
    adoptedStyleSheets: [],
    caretRangeFromPoint() { return { startContainer: currentText, startOffset: currentOffset }; },
    createRange() {
      let start;
      return {
        setStart(_node, index) { start = index; },
        setEnd() {},
        getClientRects() { return [{ left: start * 10, right: (start + 1) * 10, top: 0, bottom: 20 }]; },
      };
    },
  };
  const window = {
    innerHeight: 500,
    webkit: { messageHandlers: {
      browlingo: { postMessage: data => messages.push(JSON.parse(JSON.stringify(data))) },
    } },
    addEventListener(name, callback, options) {
      assert.equal(name, "click");
      assert.equal(options.capture, true);
      onClick = callback;
    },
  };
  const context = vm.createContext({
    window, document, Element, Node: { TEXT_NODE: 3 }, CSSStyleSheet: Stylesheet,
    performance: { now: () => clock },
  });
  vm.runInContext(source, context);
  function click(link, text, offset, props = {}) {
    currentText = { nodeType: 3, data: text, link };
    currentOffset = offset;
    const event = {
      button: 0, isTrusted: true, detail: 1, clientX: offset * 10 + 5, clientY: 10,
      composedPath: () => [new Element(link)],
      preventDefault() { this.prevented = true; },
      stopImmediatePropagation() { this.stopped = true; },
      ...props,
    };
    onClick(event);
    return event;
  }
  function link(textContent) {
    return { textContent, getAttribute: () => null, contains(node) { return node.link === this; } };
  }
  return { click, link, setTime: ms => { clock = ms; }, setMode: context.browlingoSetReading, messages, document };
}

test("Browsing Mode preserves the original link event", () => {
  const browser = reader();
  const anchor = browser.link("Find cedar here");
  assert.equal(browser.click(anchor, anchor.textContent, 6).prevented, undefined);
  assert.deepEqual(browser.messages, []);
});

test("Reading Mode looks up the tapped word and only releases a quick second tap on the same link", () => {
  const browser = reader();
  const first = browser.link("Find cedar here");
  const sameLabelDifferentLink = browser.link(first.textContent);
  browser.setMode(true, 1);
  assert.equal(browser.document.adoptedStyleSheets.length, 1);
  const tap = browser.click(first, first.textContent, 6);
  assert.equal(tap.prevented, true);
  assert.equal(tap.stopped, true);
  assert.deepEqual(browser.messages.at(-1).candidates, ["cedar"]);
  browser.setTime(100);
  assert.equal(browser.click(sameLabelDifferentLink, first.textContent, 6).prevented, true);
  browser.setTime(700);
  assert.equal(browser.click(sameLabelDifferentLink, first.textContent, 6).prevented, true);
  browser.setTime(900);
  assert.equal(browser.click(sameLabelDifferentLink, first.textContent, 6).prevented, undefined);
  assert.equal(browser.messages.at(-1).kind, "dismiss");
});

test("Non-link words keep normal events and clear a pending link", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 1);
  browser.click(anchor, "cedar", 1);
  const plainTap = browser.click(null, "the harbor", 6);
  assert.equal(plainTap.prevented, undefined);
  assert.deepEqual(browser.messages.at(-1).candidates, ["harbor"]);
  assert.equal(browser.click(anchor, "cedar", 1).prevented, true);
});

test("Mode revision resets the tap and removes the Reading Mode stylesheet", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 2);
  browser.click(anchor, "cedar", 1);
  browser.setMode(false, 3);
  browser.setMode(true, 2);
  assert.equal(browser.document.adoptedStyleSheets.length, 0);
  assert.equal(browser.click(anchor, "cedar", 1).prevented, undefined);
  browser.setMode(true, 4);
  assert.equal(browser.click(anchor, "cedar", 1, { isTrusted: false }).prevented, undefined);
  assert.equal(browser.click(anchor, "cedar", 1).prevented, true);
  assert.equal(browser.messages.at(-1).revision, 4);
});
