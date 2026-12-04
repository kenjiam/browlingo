const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "..", "App", "Reading.js"), "utf8");

function reader() {
  const listeners = new Map();
  const fontListeners = new Map();
  let resolveFont;
  let rangeShift = 0;
  let clock = 0;
  let timerID = 0;
  const timers = new Map();
  let hitTest = () => null;
  function setTime(time) {
    clock = time;
    for (const [id, timer] of timers) {
      if (timer.at > clock) continue;
      timers.delete(id);
      timer.callback();
    }
  }
  let currentText;
  let currentOffset = 0;
  const messages = [];
  const activations = [];
  const highlights = new Map();
  let mutationObserver;

  class Element {
    constructor(selector = "") { this.selector = selector; }
    matches(selectors) { return selectors.split(", ").includes(this.selector); }
    closest(selectors) { return this.matches(selectors) ? this : null; }
    getRootNode() { return document; }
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
    fonts: {
      status: "loaded",
      ready: Promise.resolve(),
      addEventListener(type, callback) {
        if (!fontListeners.has(type)) fontListeners.set(type, new Set());
        fontListeners.get(type).add(callback);
      },
      removeEventListener(type, callback) { fontListeners.get(type)?.delete(callback); },
    },
    elementFromPoint(x, y) { return hitTest(x, y); },
    caretRangeFromPoint() { return { startContainer: currentText, startOffset: currentOffset }; },
    createRange() {
      let start;
      return {
        setStart(_node, index) { start = index; this.start = index; },
        setEnd(_node, index) { this.end = index; },
        getClientRects() {
          return [{ left: start * 10 + rangeShift, right: (start + 1) * 10 + rangeShift,
            top: 0, bottom: 20, width: 10, height: 20 }];
        },
      };
    },
  };
  const window = {
    innerHeight: 500,
    innerWidth: 500,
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
    window, document, Element, MouseEvent, Node: { TEXT_NODE: 3, ELEMENT_NODE: 1 }, CSSStyleSheet: Stylesheet,
    getComputedStyle: element => ({ display: "inline", whiteSpace: "normal", ...element.style }),
    CSS: { highlights }, Highlight: class { constructor(...ranges) { this.ranges = ranges; } },
    MutationObserver: class {
      constructor(callback) { this.callback = callback; }
      observe() { mutationObserver = this; }
      disconnect() { if (mutationObserver === this) mutationObserver = undefined; }
    },
    performance: { now: () => clock },
    setTimeout(callback, delay) {
      const id = ++timerID;
      timers.set(id, { callback, at: clock + delay });
      return id;
    },
    clearTimeout(id) { timers.delete(id); },
  });
  vm.runInContext(source, context);
  function dispatch(type, target, text, offset, props = {}) {
    currentText = props.textNode ?? { nodeType: 3, data: text, target, isConnected: true };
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
  return {
    click, touch, tap, link, plainText, Element, setTime, activations, messages, document,
    setHitTest: callback => { hitTest = callback; },
    followDoubleTap: context.browlingoFollowDoubleTap, lookUpPublicationTap: context.browlingoLookUpPublicationTap,
    setMode: context.browlingoSetReading,
    showDictionarySelection: context.browlingoShowDictionarySelection,
    beginFont(isTrusted = true, announce = true) {
      document.fonts.status = "loading";
      document.fonts.ready = new Promise(resolve => { resolveFont = resolve; });
      if (announce) {
        for (const callback of fontListeners.get("loading") ?? []) callback({ isTrusted });
      }
    },
    settleFont() {
      document.fonts.status = "loaded";
      resolveFont();
      return document.fonts.ready;
    },
    moveRangeBy(x) { rangeShift = x; },
    setVisualViewport(value) { window.visualViewport = value; },
    disableCSSHighlights() { context.CSS = context.Highlight = undefined; },
    replaceCurrentText: text => {
      currentText.data = text;
      mutationObserver?.callback();
    }, highlights,
  };
}

test("Japanese taps send the whole run and preserve the exact UTF-16 hit", () => {
  const browser = reader();
  browser.setMode(true, 1);
  for (const marker of ["行", "っ", "た"]) {
    const text = "駅に行った。";
    browser.click(null, text, text.indexOf(marker));
    assert.deepEqual(browser.messages.at(-1).japanese, {
      text: "駅に行った", offset: text.indexOf(marker),
    });
  }

  const text = "𠮟った";
  browser.click(null, text, text.indexOf("っ"));
  assert.deepEqual(browser.messages.at(-1).japanese, { text, offset: 2 });
  browser.click(null, "plain cedar", 7);
  assert.equal(browser.messages.at(-1).japanese, undefined);
  assert.deepEqual(browser.messages.at(-1).candidates, ["cedar"]);
});

test("Latin context is taken from the tapped occurrence and includes the glyph anchor", () => {
  const browser = reader();
  browser.setMode(true, 1);
  const text = "after. looked after us";
  const index = text.lastIndexOf("after") + 1;
  browser.click(null, text, index);
  assert.deepEqual(browser.messages.at(-1).latin, { text, offset: index });
  assert.deepEqual(browser.messages.at(-1).anchor, [index * 10 / 500, 0, (index + 1) * 10 / 500, 20 / 500]);
  browser.click(null, "world’s", 5);
  assert.deepEqual(browser.messages.at(-1).candidates, ["world’s"]);
});

test("Dictionary ranges paint only the captured occurrence in the current text node", () => {
  const browser = reader();
  browser.setMode(true, 1);
  const text = "\u{1F331} harbor harbor";
  const start = text.lastIndexOf("harbor");
  browser.click(null, text, start + 2);
  const input = browser.messages.at(-1).dictionaryContext;
  assert.deepEqual(input, { unit: "1", text, start: 0, offset: start + 2 });
  const paint = (unit, revision, from, to) =>
    browser.showDictionarySelection(unit, revision, [[from, to]], "harbor");
  paint(input.unit, 1, start, start + 6);
  assert.deepEqual(Array.from(browser.highlights.values())[0].ranges.map(range => [range.start, range.end]),
    [[start, start + 6]]);
  paint("older", 1, 3, 9);
  assert.equal(browser.highlights.size, 1);
  browser.replaceCurrentText(text.replace("harbor", "cedar!"));
  assert.equal(browser.highlights.size, 0);
  paint(input.unit, 1, start, start + 6);
  assert.equal(browser.highlights.size, 0);
  browser.setMode(true, 2);
  paint(input.unit, 1, start, start + 6);
  assert.equal(browser.highlights.size, 0);
});

test("EPUB font layout refreshes only the live native range without registering book CSS paint", async () => {
  const browser = reader();
  const pageSheet = {};
  browser.document.adoptedStyleSheets.push(pageSheet);
  browser.setMode(true, 1, true, true, false, true);

  function lookUpCedar() {
    browser.click(null, "cedar", 2);
    return browser.messages.at(-1).dictionaryContext.unit;
  }
  const boxes = (unit, revision) => JSON.stringify(browser.showDictionarySelection(unit, revision, [[0, 5]], "cedar"));

  const first = lookUpCedar();
  assert.equal(boxes(first, 1), "[[0,0,0.02,0.04]]");
  assert.equal(browser.highlights.size, 0);
  assert.equal(browser.document.adoptedStyleSheets.length, 2);
  assert.equal(browser.document.adoptedStyleSheets[0], pageSheet);
  browser.disableCSSHighlights();
  browser.moveRangeBy(50);
  const before = browser.messages.length;
  browser.beginFont(false);
  await browser.settleFont();
  assert.equal(browser.messages.length, before);
  browser.beginFont();
  assert.equal(boxes(first, 1), "[[0.1,0,0.12,0.04]]");
  assert.equal(browser.messages.length, before);
  await browser.settleFont();
  assert.deepEqual(browser.messages.slice(before), [{ kind: "epubLookupFontLayout", revision: 1, unit: first }]);
  assert.equal(boxes(first, 1), "[[0.1,0,0.12,0.04]]");

  browser.beginFont();
  browser.moveRangeBy(0);
  const second = lookUpCedar();
  const afterRetap = browser.messages.length;
  assert.equal(boxes(second, 1), "[[0,0,0.02,0.04]]");
  browser.showDictionarySelection(first, 1, [], "");
  await browser.settleFont();
  assert.deepEqual(browser.messages.slice(afterRetap), [{ kind: "epubLookupFontLayout", revision: 1, unit: second }]);

  const after = browser.messages.length;
  browser.beginFont();
  browser.showDictionarySelection(second, 1, [], "");
  await browser.settleFont();
  assert.equal(browser.messages.length, after);

  browser.beginFont(true, false);
  boxes(second, 1);
  browser.setMode(true, 2, true, true, false, true);
  assert.equal(boxes(second, 1), undefined);
  const third = lookUpCedar();
  assert.equal(boxes(third, 2), "[[0,0,0.02,0.04]]");
  browser.showDictionarySelection(second, 1, [], "");
  await browser.settleFont();
  assert.deepEqual(browser.messages.slice(after).map(({ revision, kind, unit }) => ({ revision, kind, unit })), [
    { revision: 2, kind: "lookup", unit: undefined },
    { revision: 2, kind: "epubLookupFontLayout", unit: third },
  ]);
});

test("EPUB native overlay normalizes visual range rects once while zoomed and offset", () => {
  const browser = reader();
  browser.setMode(true, 1, true, true, false, true);
  browser.click(null, "cedar", 2);
  const { unit } = browser.messages.at(-1).dictionaryContext;
  browser.setVisualViewport({ width: 400, height: 320, offsetLeft: 40, offsetTop: 60, scale: 1.25 });
  browser.moveRangeBy(80);

  const boxes = browser.showDictionarySelection(unit, 1, [[0, 5]], "cedar");
  assert.equal(JSON.stringify(boxes), "[[0.2,0,0.225,0.0625]]");
});

test("Only enabled study taps carry nearby rendered text, including inline siblings", () => {
  const browser = reader();
  const target = new browser.Element();
  const part = data => ({ nodeType: 3, data, length: data.length, isConnected: true, getRootNode: () => browser.document });
  function element(children, style = {}, selector = "", element = new browser.Element(selector)) {
    Object.assign(element, { nodeType: 1, style, firstChild: children[0], lastChild: children.at(-1) });
    children.forEach((child, index) => Object.assign(child, {
      parentElement: element, previousSibling: children[index - 1], nextSibling: children[index + 1],
    }));
    return element;
  }
  const tap = Object.assign(part("cedar"), { target });
  element([
    part("Find\n"),
    element([part("hidden note")], { display: "none" }),
    element([tap], {}, "", target),
    element([part("hidden annotation")], {}, "rt"),
    part(" here。"),
    element([part("different block")], { display: "block" }),
    part("other prose"),
  ], { display: "block" });

  browser.setMode(true, 1, false, false, true);
  browser.click(target, tap.data, 2, { textNode: tap });
  assert.deepEqual(browser.messages.at(-1).studyContext, {
    text: "Find cedar here。", offset: 7, leadingCut: false, trailingCut: false,
  });
  browser.setMode(true, 2, false, false, false);
  browser.click(target, tap.data, 2, { textNode: tap });
  assert.deepEqual(browser.messages.at(-1).candidates, ["cedar"]);
  assert.equal(browser.messages.at(-1).studyContext, undefined);
});

test("Study capture keeps its UTF-16 window around the tapped glyph", () => {
  const browser = reader();
  browser.setMode(true, 1, false, false, true);
  const target = browser.plainText;
  Object.assign(target, { style: { display: "block" } });
  const text = "🌱".repeat(142) + " cedar " + "tree ".repeat(90);
  const tap = { nodeType: 3, data: text, target, parentElement: target, isConnected: true, getRootNode: () => browser.document };
  browser.click(target, text, text.indexOf("cedar") + 1, { textNode: tap });
  const context = browser.messages.at(-1).studyContext;
  assert.equal(context.text[context.offset], "e");
  assert.ok(context.text.length <= 360);
  assert.equal(context.leadingCut, true);
  assert.equal(context.trailingCut, true);
  assert.ok(context.text.isWellFormed());
});

test("Japanese link taps keep the native double-tap and cancellation behavior", () => {
  const browser = reader();
  const anchor = browser.link("食べなかった");
  browser.setMode(true, 1, true);
  browser.tap(anchor, 4);
  assert.deepEqual(browser.messages, []);
  browser.setTime(570);
  assert.deepEqual(browser.messages.at(-1).japanese, { text: "食べなかった", offset: 4 });
  browser.setTime(1_000);
  browser.tap(anchor, 4);
  browser.setTime(1_180);
  browser.tap(anchor, 4);
  browser.setTime(1_900);
  assert.equal(browser.activations.length, 1);
  assert.equal(browser.messages.filter(message => message.kind === "lookup").length, 1);
});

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

test("iOS waits to mount a lookup card for a link while keeping plain-text lookup immediate", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setMode(true, 1, true);
  browser.tap(anchor);
  assert.deepEqual(browser.messages, []);
  browser.setTime(549);
  assert.deepEqual(browser.messages, []);
  browser.setTime(550);
  assert.deepEqual(browser.messages[0].candidates, ["cedar"]);
  assert.deepEqual(browser.activations, []);

  browser.setTime(700);
  browser.tap(anchor);
  browser.touch("pointerdown");
  browser.touch("pointerup");
  assert.deepEqual(browser.messages.at(-1).candidates, ["harbor"]);
  browser.setTime(1400);
  assert.deepEqual(browser.messages.map(message => message.candidates), [["cedar"], ["harbor"]]);
});

test("iOS also defers a click-only link lookup and ignores a late compatibility click after activation", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setHitTest(() => anchor);
  browser.setMode(true, 1, true);
  assert.equal(browser.click(anchor, "cedar", 1, { pointerType: "mouse" }).prevented, true);
  assert.deepEqual(browser.messages, []);
  browser.setTime(250);
  const point = { x: 0.5, y: 0.2 };
  browser.followDoubleTap([point, point], 1);
  assert.equal(browser.click(anchor, "cedar", 1, { pointerType: "mouse" }).prevented, true);
  browser.setTime(1200);
  assert.deepEqual(browser.messages.map(message => message.kind), ["dismiss"]);
  assert.equal(browser.activations.length, 1);
});

test("UIKit completes a same-link double tap when the DOM only delivers the first touch", () => {
  const browser = reader();
  const anchor = browser.link("cedar");
  browser.setHitTest((x, y) => (x >= 240 && x <= 260 && y === 100 ? anchor : null));
  browser.setMode(true, 1, true);
  browser.tap(anchor);
  browser.setTime(250);
  browser.followDoubleTap([{ x: 0.49, y: 0.2 }, { x: 0.51, y: 0.2 }], 1);
  browser.setTime(1200);
  assert.deepEqual(browser.messages.map(message => message.kind), ["dismiss"]);
  assert.equal(browser.activations.length, 1);
  assert.equal(browser.activations[0].target, anchor);
});

test("DOM recognition and UIKit recognition share one activation in either order", () => {
  for (const nativeFirst of [true, false]) {
    const browser = reader();
    const anchor = browser.link("cedar");
    browser.setHitTest(() => anchor);
    browser.setMode(true, 1, true);
    browser.tap(anchor);
    browser.setTime(250);
    browser.touch("pointerdown", anchor, "cedar", 1);
    const both = [{ x: 0.5, y: 0.2 }, { x: 0.5, y: 0.2 }];
    if (nativeFirst) browser.followDoubleTap(both, 1);
    browser.touch("pointerup", anchor, "cedar", 1);
    if (!nativeFirst) browser.followDoubleTap(both, 1);
    browser.setTime(1300);
    assert.deepEqual(browser.messages.map(message => message.kind), ["dismiss"]);
    assert.equal(browser.activations.length, 1);
  }
});

test("Native double taps ignore different anchors, stale pages and Browsing Mode", () => {
  const browser = reader();
  const first = browser.link("cedar");
  const second = browser.link("cedar");
  browser.setHitTest(x => x < 250 ? first : second);
  const left = { x: 0.49, y: 0.2 };
  const right = { x: 0.51, y: 0.2 };
  browser.setMode(true, 2, true);
  browser.followDoubleTap([left, right], 2);
  browser.followDoubleTap([left, left], 1);
  browser.setMode(false, 3, true);
  browser.followDoubleTap([left, left], 3);
  assert.deepEqual(browser.activations, []);
  assert.deepEqual(browser.messages, []);
});

test("A native publication touch looks up text without a DOM touch end", () => {
  const browser = reader();
  browser.setHitTest(() => browser.plainText);
  browser.setMode(true, 1, true, true);
  browser.touch("pointerdown", browser.plainText, "cedar", 2);
  browser.lookUpPublicationTap({ x: 0.05, y: 0.02 }, 1);
  assert.deepEqual(browser.messages.map(message => message.candidates), [["cedar"]]);
});

test("A publication emits one lookup when UIKit and the DOM report the same touch", () => {
  for (const order of ["native first", "DOM first"]) {
    const browser = reader();
    browser.setHitTest(() => browser.plainText);
    browser.setMode(true, 1, true, true);
    browser.touch("pointerdown", browser.plainText, "cedar", 2);
    if (order === "native first") browser.lookUpPublicationTap({ x: 0.05, y: 0.02 }, 1);
    browser.touch("pointerup", browser.plainText, "cedar", 2);
    if (order === "DOM first") browser.lookUpPublicationTap({ x: 0.05, y: 0.02 }, 1);
    assert.deepEqual(browser.messages.map(message => message.candidates), [["cedar"]], order);
  }
});

test("The native publication fallback stays out of links, controls, ordinary pages and stale revisions", () => {
  const browser = reader();
  const point = { x: 0.05, y: 0.02 };
  browser.setMode(true, 1, true);
  browser.setHitTest(() => browser.plainText);
  browser.lookUpPublicationTap(point, 1);
  browser.setMode(true, 2, true, true);
  browser.lookUpPublicationTap(point, 1);
  browser.setHitTest(() => browser.link("cedar"));
  browser.lookUpPublicationTap(point, 2);
  browser.setHitTest(() => new browser.Element("button"));
  browser.lookUpPublicationTap(point, 2);
  assert.deepEqual(browser.messages, []);
  assert.deepEqual(browser.activations, []);
});

test("leaves YouTube-family documents alone before installing any browser hooks", () => {
  for (const hostname of ["www.youtube.com", "M.YouTube.com.", "youtu.be", "www.youtube-nocookie.com"]) {
    // No DOM stub is supplied: installing any observer or tap hook would throw.
    const context = vm.createContext({ location: { hostname } });
    vm.runInContext(source, context);
    assert.equal(context.browlingoSetReading, undefined);
  }
});
