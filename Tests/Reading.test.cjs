const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "Reading.js"), "utf8");

function reader() {
  const listeners = new Map();
  let clock = 0;
  let currentText;
  let currentOffset = 0;
  const messages = [];

  class Element {
    constructor(selector = "") { this.selector = selector; }
    matches(selectors) { return selectors.split(", ").includes(this.selector); }
    contains(node) { return this === node || node.target === this; }
    getAttribute() { return null; }
  }
  const plainText = new Element();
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
      if (name.startsWith("pointer")) assert.equal(options.passive, true);
      const callbacks = listeners.get(name) ?? [];
      callbacks.push({ callback, capture: Boolean(options.capture) });
      listeners.set(name, callbacks);
    },
  };
  const context = vm.createContext({
    window, document, Element, Node: { TEXT_NODE: 3 }, CSSStyleSheet: Stylesheet,
    performance: { now: () => clock },
  });
  vm.runInContext(source, context);
  function dispatch(type, target, text, offset, props = {}) {
    currentText = { nodeType: 3, data: text, target };
    currentOffset = offset;
    const pointer = type.startsWith("pointer");
    const event = {
      type, timeStamp: clock, button: 0, isTrusted: true, detail: pointer ? 0 : 1,
      pointerType: pointer ? "touch" : undefined, pointerId: 1, isPrimary: true,
      clientX: offset * 10 + 5, clientY: 10,
      composedPath: () => [target],
      preventDefault() { this.defaultPrevented = this.prevented = true; },
      stopImmediatePropagation() { this.stopped = true; },
      ...props,
    };
    const callbacks = listeners.get(type) ?? [];
    for (const { callback } of callbacks.filter(entry => entry.capture)) callback(event);
    if (!event.stopped && !event.stoppedByPage) {
      for (const { callback } of callbacks.filter(entry => !entry.capture)) callback(event);
    }
    return event;
  }
  function click(target, text, offset, props) {
    return dispatch("click", target ?? plainText, text, offset, props);
  }
  function touch(type, target = plainText, text = "harbor", offset = 2, props) {
    return dispatch(type, target, text, offset, props);
  }
  function link(textContent) {
    const anchor = new Element("a[href]");
    anchor.textContent = textContent;
    return anchor;
  }
  return { click, touch, link, plainText, Element, setTime: ms => { clock = ms; },
    setMode: context.browlingoSetReading, messages, document };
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

test("A short touch on plain text looks it up with or without a compatibility click", () => {
  const browser = reader();
  browser.touch("pointerdown");
  browser.touch("pointerup");
  assert.deepEqual(browser.messages, []);

  browser.setMode(true, 1);
  const anchor = browser.link("cedar");
  assert.equal(browser.click(anchor, "cedar", 1).prevented, true);
  browser.touch("pointerdown");
  browser.setTime(75);
  const up = browser.touch("pointerup");
  assert.equal(up.prevented, undefined);
  assert.equal(up.stopped, undefined);
  assert.deepEqual(browser.messages.at(-1).candidates, ["harbor"]);

  const count = browser.messages.length;
  for (const properties of [{ pointerType: "touch" }, {}]) {
    const compatibilityClick = browser.click(null, "harbor", 2, properties);
    assert.equal(compatibilityClick.prevented, undefined);
    assert.equal(compatibilityClick.stopped, undefined);
    assert.equal(browser.messages.length, count);
  }

  browser.touch("pointerdown", browser.plainText, "harbor", 2, { pointerType: "mouse" });
  browser.click(null, "harbor", 2, { pointerType: "mouse" });
  assert.equal(browser.messages.length, count + 1);
  assert.equal(browser.click(anchor, "cedar", 1).prevented, true);
});

test("Dragging, scrolling, a context menu, or canceling a touch does not look up text", () => {
  for (const interrupt of ["pointermove", "scroll", "contextmenu", "pointercancel"]) {
    const browser = reader();
    browser.setMode(true, 1);
    browser.touch("pointerdown");
    browser.setTime(25);
    browser.touch(interrupt, browser.plainText, "harbor", interrupt === "pointermove" ? 4 : 2);
    browser.setTime(50);
    browser.touch("pointerup");
    browser.click(null, "harbor", 2);
    assert.deepEqual(browser.messages, [], interrupt);
  }
});

test("Long presses and multi-finger gestures do not look up text", () => {
  const browser = reader();
  browser.setMode(true, 1);
  browser.touch("pointerdown");
  browser.setTime(600);
  browser.touch("pointerup");
  browser.click(null, "harbor", 2);
  assert.deepEqual(browser.messages, []);

  browser.touch("pointerdown");
  browser.touch("pointerdown", browser.plainText, "harbor", 3, { pointerId: 2, isPrimary: false });
  browser.touch("pointerup", browser.plainText, "harbor", 3, { pointerId: 2, isPrimary: false });
  browser.touch("pointerup");
  assert.deepEqual(browser.messages, []);
  browser.touch("pointerdown");
  browser.touch("pointerup");
  assert.deepEqual(browser.messages.at(-1).candidates, ["harbor"]);
});

test("Touch tracking leaves interactive page elements and consumed gestures alone", () => {
  const browser = reader();
  browser.setMode(true, 1);
  for (const selector of ["button", "summary", '[role~="button"]', "[onclick]"]) {
    const control = new browser.Element(selector);
    browser.touch("pointerdown", control);
    const up = browser.touch("pointerup", control);
    assert.equal(up.prevented, undefined);
    assert.equal(up.stopped, undefined);
    assert.equal(browser.click(control, "harbor", 2).prevented, undefined);
  }
  for (const props of [{ defaultPrevented: true }, { stoppedByPage: true }]) {
    browser.touch("pointerdown");
    browser.touch("pointerup", browser.plainText, "harbor", 2, props);
    browser.click(null, "harbor", 2);
  }
  assert.deepEqual(browser.messages, []);
});

test("A touch on a link still lets native clicks handle Reading Mode navigation", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 1);
  for (const expected of [true, undefined]) {
    browser.touch("pointerdown", anchor, "cedar");
    browser.touch("pointerup", anchor, "cedar");
    const beforeClick = browser.messages.length;
    assert.equal(browser.click(anchor, "cedar", 2, { pointerType: "touch" }).prevented, expected);
    assert.equal(browser.messages.length, beforeClick + 1);
    browser.setTime(100);
  }
  assert.deepEqual(browser.messages.map(message => message.kind), ["lookup", "dismiss"]);
});
