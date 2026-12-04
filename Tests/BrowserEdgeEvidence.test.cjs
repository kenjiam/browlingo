const test = require("node:test");
const assert = require("node:assert/strict");
const { edgeEvidence } = require("../App/BrowserEdgeEvidence.js");

const viewport = { left: 0, top: 0, right: 400, bottom: 670 };
const rect = (top, bottom) => ({ top, bottom });
const defaultStyle = {
  position: "static", top: "auto", bottom: "auto", overflowY: "visible",
  backgroundColor: "rgb(37, 82, 126)", backgroundImage: "none", backgroundClip: "border-box",
  opacity: "1", visibility: "visible", filter: "none", backdropFilter: "none", mixBlendMode: "normal",
  maskImage: "none", clipPath: "none", transform: "none",
};

function element(css = {}, bounds = rect(0, 100), parentElement = null, tagName = "DIV") {
  return { css: { ...defaultStyle, ...css }, getBoundingClientRect: () => bounds, parentElement, tagName };
}

function sample(edge, hit) {
  return edgeEvidence(viewport, edge, hit, node => node.css, new Set());
}

test("ordinary content is automatic and fixed edges are independent", () => {
  const top = element({ position: "fixed", top: "0px" }, rect(0, 54));
  const bottom = element({ position: "fixed", bottom: "0px" }, rect(614, 670));
  const paper = element();
  assert.equal(sample("top", () => paper), "plain");
  assert.equal(sample("bottom", () => paper), "plain");
  assert.deepEqual(sample("top", (_, y) => y < 20 ? top : paper), [37, 82, 126]);
  assert.equal(sample("bottom", (_, y) => y < 20 ? top : paper), "plain");
  assert.deepEqual(sample("bottom", (_, y) => y > 625 ? bottom : paper), [37, 82, 126]);
});

test("a sticky surface is eligible only while it occupies the viewport boundary", () => {
  const stickyStyle = { position: "sticky", top: "0px" };
  assert.equal(sample("top", () => element(stickyStyle, rect(16, 74))), "plain");
  const sticky = element(stickyStyle, rect(0, 54));
  assert.deepEqual(sample("top", () => sticky), [37, 82, 126]);
  assert.equal(sample("top", () => element(stickyStyle, rect(-55, -1))), "plain");
  const root = element();
  const body = element({}, rect(0, 800), root);
  const scroller = element({ overflowY: "auto" }, rect(0, 200), body);
  assert.equal(sample("top", () => element(stickyStyle, rect(0, 54), scroller)), "plain");
});

test("gradient, translucent, filtered, iframe and split layers give no representative color", () => {
  const fixed = { position: "fixed", top: "0px" };
  for (const style of [{ backgroundImage: "linear-gradient(red, blue)" }, { opacity: ".8" },
    { backdropFilter: "blur(5px)" }, { backgroundColor: "rgba(37, 82, 126, .5)" },
    { backgroundColor: "rgb(260, 0, 0)", backgroundClip: "text" }]) {
    assert.equal(sample("top", () => element({ ...fixed, ...style })), "uncertain");
  }
  const left = element(fixed);
  const right = element(fixed);
  assert.equal(sample("top", x => x < 200 ? left : right), "uncertain");
  const frame = element({}, rect(0, 54), left, "IFRAME");
  assert.equal(sample("top", x => x > 200 ? frame : left), "uncertain");
});

test("a small badge or separator does not produce a false solid edge", () => {
  const fixed = { position: "fixed", top: "0px" };
  const badge = element(fixed);
  const paper = element();
  assert.equal(sample("top", x => x < 40 ? badge : paper), "uncertain");
  assert.equal(sample("top", () => element(fixed, rect(0, 4))), "plain");
});
