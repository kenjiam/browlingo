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
  const activations = [];

  class Element {
    constructor(selector = "") { this.selector = selector; }
    matches(selectors) { return selectors.split(", ").includes(this.selector); }
    contains(node) { return this === node || node.target === this; }
    getAttribute() { return null; }
    dispatchEvent(event) {
      const { prevented } = dispatch(event.type, this, this.textContent ?? "", 0, event);
      if (!prevented) activations.push({ target: this, event });
      return !prevented;
    }
  }
  const plainText = new Element();
  class Stylesheet { replaceSync() {} }
  class MouseEvent {
    constructor(type, options) { Object.assign(this, { type, isTrusted: false }, options); }
  }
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
    window, document, Element, MouseEvent, Node: { TEXT_NODE: 3 }, CSSStyleSheet: Stylesheet,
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
  function tap(anchor, offset = 1, props) {
    touch("pointerdown", anchor, anchor.textContent, offset, props);
    return touch("pointerup", anchor, anchor.textContent, offset, props);
  }
  return { click, touch, tap, link, plainText, Element, setTime: ms => { clock = ms; },
    setMode: context.browlingoSetReading, activations, messages, document };
}

test("Browsing Mode preserves the original link event", () => {
  const browser = reader();
  const anchor = browser.link("Find cedar here");
  browser.tap(anchor, 6);
  browser.tap(anchor, 6);
  assert.equal(browser.click(anchor, anchor.textContent, 6, { pointerType: "touch" }).prevented, undefined);
  assert.deepEqual(browser.messages, []);
  assert.deepEqual(browser.activations, []);
});

test("Reading Mode looks up the word on the first mouse click and releases the second click on the same link", () => {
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

test("Two short touches activate the same link once even if WebKit omits compatibility clicks", () => {
  for (const clicks of [[false, false], [false, true], [true, false], [true, true]]) {
    const browser = reader();
    const anchor = browser.link("Find cedar here");
    browser.setMode(true, 1);
    for (const [index, producesClick] of clicks.entries()) {
      const up = browser.tap(anchor, 6);
      assert.equal(up.prevented, undefined);
      assert.equal(up.stopped, undefined);
      assert.equal(browser.activations.length, index);
      if (producesClick) {
        // WebKit can retarget a touch's mouse click to another point on the anchor.
        const click = browser.click(anchor, anchor.textContent, 2, { pointerType: "mouse" });
        assert.equal(click.prevented, true);
        assert.equal(click.stopped, true);
      }
      browser.setTime(100);
    }
    assert.deepEqual(browser.messages.map(message => message.kind), ["lookup", "dismiss"]);
    assert.deepEqual(browser.messages[0].candidates, ["cedar"]);
    assert.equal(browser.activations[0].target, anchor);
    assert.equal(browser.activations[0].event.type, "click");
    assert.equal(browser.activations[0].event.bubbles, true);
  }
});

test("Touch navigation requires the same anchor within the double-tap window", () => {
  const browser = reader();
  const first = browser.link("cedar");
  const second = browser.link("cedar");
  browser.setMode(true, 1);
  browser.tap(first);
  browser.setTime(100);
  browser.tap(second);
  browser.setTime(700);
  browser.tap(second);
  assert.deepEqual(browser.activations, []);
  assert.deepEqual(browser.messages.map(message => message.kind), ["lookup", "lookup", "lookup"]);
  browser.setTime(850);
  browser.tap(second);
  assert.equal(browser.activations[0].target, second);
});

test("A scroll, long press, or second finger on a link cannot finish a pair of taps", () => {
  for (const interruption of ["scroll", "pointermove", "pointercancel", "contextmenu", "long press", "second finger"]) {
    const browser = reader();
    const anchor = browser.link("cedar");
    browser.setMode(true, 1);
    browser.tap(anchor);
    browser.setTime(100);
    browser.touch("pointerdown", anchor, "cedar", 1);
    if (interruption === "long press") {
      browser.setTime(490);
    } else if (interruption === "second finger") {
      browser.touch("pointerdown", anchor, "cedar", 1, { pointerId: 2, isPrimary: false });
      browser.touch("pointerup", anchor, "cedar", 1, { pointerId: 2, isPrimary: false });
    } else {
      browser.touch(interruption, anchor, "cedar", interruption === "pointermove" ? 3 : 1);
    }
    browser.touch("pointerup", anchor, "cedar", 1);
    const compatibilityClick = browser.click(anchor, "cedar", 1, { pointerType: "touch" });
    assert.equal(compatibilityClick.prevented, true, interruption);
    assert.deepEqual(browser.activations, [], interruption);
    assert.equal(browser.messages.length, 1, interruption);
    browser.tap(anchor);
    assert.deepEqual(browser.activations, [], interruption);
    assert.equal(browser.messages.length, 2, interruption);
  }
});

test("Modified link interactions keep ordinary event handling", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 1);
  for (const key of ["altKey", "ctrlKey", "metaKey", "shiftKey"]) {
    const props = { [key]: true };
    browser.tap(anchor, 1, props);
    assert.equal(browser.click(anchor, "cedar", 1, { ...props, pointerType: "touch" }).prevented, undefined);
    assert.equal(browser.click(anchor, "cedar", 1, { ...props, pointerType: "mouse" }).prevented, undefined);
  }
  assert.deepEqual(browser.messages, []);
  assert.deepEqual(browser.activations, []);
});

test("A mouse click cannot be the second tap of a touch pair", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 1);
  browser.tap(anchor);
  browser.touch("pointerdown", anchor, "cedar", 1, { pointerType: "mouse" });
  assert.equal(browser.click(anchor, "cedar", 1, { pointerType: "mouse" }).prevented, true);
  assert.deepEqual(browser.activations, []);
  assert.deepEqual(browser.messages.map(message => message.kind), ["lookup", "lookup"]);
});
