// Optional local browser check. Use an existing Playwright installation and its WebKit browser.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { webkit, devices } = require(process.env.BROWLINGO_PLAYWRIGHT_PACKAGE || "playwright");

const fixture = name => fs.readFileSync(path.join(__dirname, "..", "TestFixtures", name), "utf8");
const script = name => fs.readFileSync(path.join(__dirname, "..", "App", name), "utf8");
const pageURL = "https://translation.test/TestTranslationPage.html";
const post = "The tide chart makes a big difference today.";
const reply = "The lower trail is still dry.";

async function open(browser, colorScheme, url = pageURL) {
  const page = await browser.newPage({ ...devices["iPhone 15"], colorScheme });
  await page.route("https://translation.test/**", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    return route.fulfill({ contentType: "text/html", body: fixture(file) });
  });
  const instrumentFixture = () => {
    window.messages = [];
    window.webkit ??= {};
    window.webkit.messageHandlers ??= {};
    window.webkit.messageHandlers.browlingo = { postMessage: message => messages.push(message) };
    window.webkit.messageHandlers.browlingoTranslationChanged = { postMessage: token => messages.push(token) };
    window.testRoots = new WeakMap();
    const attach = Element.prototype.attachShadow;
    Element.prototype.attachShadow = function (options) {
      const shadow = attach.call(this, options);
      testRoots.set(this, shadow);
      return shadow;
    };
  };
  await page.addInitScript({ content: "(" + instrumentFixture.toString() + ")();\n" +
    script("Reading.js") + "\n" + script("TranslatePage.js") });
  await page.goto(url);
  await page.evaluate(() => browlingoSetReading(true, 1));
  return page;
}

async function verifyBilingual(page) {
  const result = await page.evaluate(() => {
    window.authored = document.body.innerHTML;
    const initial = document.querySelector("#post-link");
    const counts = () => [
      document.querySelector("#message").children.length,
      document.querySelector("#reply").children.length,
      document.querySelector("#grid").children.length,
      document.querySelectorAll("#routes li").length,
      document.querySelectorAll("#tides td, #tides th").length,
      document.querySelectorAll("h1,h2").length,
    ];
    const before = counts();
    const source = document.querySelector("#post");
    const request = browlingoTranslation.capture("page", "bilingual");
    const outputs = request.segments.map(({ id, text }) => ({ id, text: "Fixture translation: " + text + " <img>" }));
    const stale = browlingoTranslation.apply("stale", outputs, "parallel", "ja");
    const applied = browlingoTranslation.apply("bilingual", outputs, "parallel", "ja");
    const host = source.lastElementChild;
    const display = testRoots.get(host).firstElementChild;
    const range = document.createRange();
    range.setStartBefore(source.firstChild);
    range.setEndAfter(host.previousSibling);
    const authoredBottom = range.getBoundingClientRect().bottom;
    const computed = getComputedStyle(display);
    return {
      before, after: counts(), stale, applied, segments: request.segments.map(({text}) => text),
      translationTop: display.getBoundingClientRect().top, authoredBottom,
      inFlexChild: host.closest("#message-body")?.parentElement.id,
      separateReply: Boolean(testRoots.get(document.querySelector("#reply-text").lastElementChild)),
      innerList: Boolean(testRoots.get(document.querySelector("#inner-route").lastElementChild)),
      outerBeforeList: Boolean(testRoots.get(document.querySelector("#outer-route ol").previousElementSibling)),
      inCell: Boolean(testRoots.get(document.querySelector("#tide").lastElementChild)),
      literal: display.textContent, imageCount: display.querySelectorAll("img").length,
      display: computed.display, fontStyle: computed.fontStyle, opacity: computed.opacity,
      fontSize: parseFloat(computed.fontSize), originalSize: parseFloat(getComputedStyle(source).fontSize),
      preservesLink: initial === document.querySelector("#post-link") && initial.dataset.intent === "table",
      exposed: host.shadowRoot !== null || document.body.textContent.includes("Fixture translation:"),
    };
  });
  assert.deepEqual(result.before, [3, 3, 2, 3, 4, 3]);
  assert.deepEqual(result.after, result.before);
  assert.equal(result.stale.count, 0);
  assert.equal(result.applied.count, result.segments.length);
  assert.ok(result.segments.includes("Translation fixture"));
  assert.ok(result.segments.includes("The cedar grows beside the harbor, where boats rest."));
  assert.deepEqual(result.segments.filter(text => text.includes("tide chart") || text.includes("lower trail")), [post, reply]);
  for (const wanted of ["Follow the outer trail.", "Take the inner path.", "The tide is low.",
    "Harbor conditions", "The harbor is calm at dawn.", "A view of the northern shore.",
    "Slack tide", "The water is nearly still.", "A bright outlook.", "The path leads back to town.",
    "First line\nSecond line", "New group", "Set out early", "Check the wind.", "Wait until daylight."]) {
    assert.ok(result.segments.includes(wanted), "Missing contextual unit " + JSON.stringify(wanted));
  }
  assert.doesNotMatch(result.segments.join("\n"), /\b(Mina|Sol|Select harbor|Like|Reply|Private note|Draft contents|My draft reply|Hidden annotation|doNotTranslateCode)\b/u);
  assert.ok(result.translationTop >= result.authoredBottom);
  assert.equal(result.inFlexChild, "message");
  assert.ok(result.separateReply && result.innerList && result.outerBeforeList && result.inCell);
  assert.equal(result.display, "block");
  assert.equal(result.fontStyle, "normal");
  assert.equal(result.opacity, "0.9");
  assert.ok(result.fontSize < result.originalSize);
  assert.ok(result.preservesLink);
  assert.equal(result.literal, "Fixture translation: " + post + " <img>");
  assert.equal(result.imageCount, 0);
  assert.equal(result.exposed, false);
  await page.getByRole("button", { name: "React to reply" }).click();
  assert.equal(await page.locator("#react").getAttribute("data-reacted"), "true");
  assert.equal(await page.evaluate(() => {
    browlingoTranslation.clear();
    document.querySelector("#react").removeAttribute("data-reacted");
    return document.body.innerHTML === authored;
  }), true);
}

async function verifySelectionAndRestoredGestures(page) {
  const selection = await page.evaluate(() => {
    const source = document.querySelector("#selected");
    const original = source.firstChild;
    const range = document.createRange();
    range.setStart(original, 1);
    range.setEnd(original, 5);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    const captured = browlingoTranslation.capture("selection", "selection");
    getSelection().removeAllRanges();
    const shown = browlingoTranslation.apply("selection", [{ id: 0, text: "Selected words" }], "translationOnly", "ja");
    const outside = source.innerText;
    const hidden = original.parentNode !== source && getComputedStyle(original.parentNode).display === "none";
    browlingoTranslation.setStyle("selection", "parallel");
    const switched = source.firstChild === original && original.data === "harbor";
    browlingoTranslation.clear();
    return { captured: captured.segments, shown, outside, hidden, switched, restored: source.firstChild === original };
  });
  assert.deepEqual(selection.captured, [{ id: 0, text: "arbo" }]);
  assert.deepEqual(selection.shown, { count: 1, partial: false });
  assert.equal(selection.outside, "hr");
  assert.ok(selection.hidden && selection.switched && selection.restored);

  const protectedPart = await page.evaluate(() => {
    const link = document.querySelector("#post-link");
    const range = document.createRange();
    range.selectNodeContents(link);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    const captured = browlingoTranslation.capture("selection", "link");
    getSelection().removeAllRanges();
    const result = browlingoTranslation.apply("link", [{ id: 0, text: "Chart translation" }], "translationOnly", "ja");
    const retainsLink = link.innerText === "tide chart" && link.getAttribute("href") === "#structure";
    browlingoTranslation.clear();
    return { segments: captured.segments, result, retainsLink };
  });
  assert.deepEqual(protectedPart, { segments: [{ id: 0, text: "tide chart" }], result: { count: 1, partial: true }, retainsLink: true });

  const cedar = page.locator("#destination");
  await cedar.scrollIntoViewIfNeeded();
  const box = await cedar.boundingBox();
  const tap = () => page.touchscreen.tap(box.x + box.width / 2, box.y + box.height / 2);
  await tap();
  assert.equal(page.url(), pageURL);
  assert.ok(await page.evaluate(() => messages.some(message => message.candidates?.includes("cedar"))));
  await tap();
  await page.waitForURL("**/TestDestination.html");
  assert.equal(await page.evaluate(() => browlingoTranslation.apply("bilingual", [], "parallel", "ja").count), 0);

  await page.goto(pageURL);
  await page.locator("#destination").tap();
  await page.waitForURL("**/TestDestination.html");
}

async function verifyInlineLookup(page) {
  await page.evaluate(() => browlingoSetReading(true, 1, true));
  async function tapGlyph(selector, offset) {
    const [x, y] = await page.locator(selector).evaluate((element, offset) => {
      const range = document.createRange();
      range.setStart(element.firstChild, offset);
      range.setEnd(element.firstChild, offset + 1);
      messages.length = 0;
      const box = range.getBoundingClientRect();
      return [box.left + box.width / 2, box.top + box.height / 2];
    }, offset);
    await page.touchscreen.tap(x, y);
  }

  async function tap(selector, offset = 1) {
    await tapGlyph(selector, offset);
    await page.waitForFunction(() => messages.some(message => message.kind === "lookup"), null, { timeout: 5000 });
    return page.evaluate(() => messages.findLast(message => message.kind === "lookup"));
  }

  for (const [word, prefix, suffix] of [["bruising", "bruis", "ing"], ["lawmakers", "law", "makers"]]) {
    const plain = await tap("#plain-" + word);
    for (const child of ["", " strong"]) {
      const split = await tap("#split-" + word + " a" + child);
      assert.deepEqual(split.candidates, plain.candidates);
      const { unit, text, offset, start } = split.dictionaryContext;
      assert.equal(text, plain.dictionaryContext.text);
      assert.equal(offset, child ? prefix.length + 1 : 1);
      assert.equal(split.studyContext, undefined);
      assert.deepEqual(await page.evaluate(({ unit, start, text }) => {
        browlingoShowDictionarySelection(unit, 1, [[start, start + text.length]], text);
        const highlight = CSS.highlights.get("browlingo-dictionary-selection");
        return [...highlight].map(range => [range.toString(), range.startContainer.parentElement.closest("p").id]);
      }, { unit, start, text }), [[prefix, "split-" + word], [suffix, "split-" + word]]);
      await page.evaluate(() => browlingoShowDictionarySelection(null, 1, [], ""));
      assert.equal(await page.evaluate(() => CSS.highlights.size), 0);
    }
  }

  // Keep an unlinked split, a real space, and rendered/semantic separators on the same synthetic page.
  await page.evaluate(() => {
    document.body.innerHTML = '<p id="inline">🌱 bruis<em><strong>ing</strong></em> again.</p>' +
      '<p id="space">law <strong>makers</strong></p>' +
      '<p id="line">law<br><strong>makers</strong></p>' +
      '<div id="block">law<p><strong>makers</strong></p></div>' +
      '<p id="hidden">law<span hidden>ignored</span><strong>makers</strong></p>' +
      '<p id="unselectable">law<span style="-webkit-user-select:none">ignored</span><strong>makers</strong></p>' +
      '<p id="language">law<span lang="en"><strong>makers</strong></span></p>' +
      '<style>#generated strong::before { content: "-" }</style>' +
      '<p id="generated">law<strong>makers</strong></p>';
  });
  const unlinked = await tap("#inline strong");
  assert.deepEqual(unlinked.candidates, ["bruising"]);
  assert.equal(unlinked.dictionaryContext.text, "🌱 bruising again.");
  assert.equal(unlinked.dictionaryContext.offset, 9);
  assert.equal(await page.evaluate(async ({ unit }) => {
    browlingoShowDictionarySelection(unit, 1, [[3, 11]], "bruising");
    if (!CSS.highlights.has("browlingo-dictionary-selection")) return false;
    document.querySelector("#inline em").before(document.createElement("br"));
    await Promise.resolve();
    browlingoShowDictionarySelection(unit, 1, [[3, 11]], "bruising");
    return !CSS.highlights.has("browlingo-dictionary-selection");
  }, unlinked.dictionaryContext), true);
  for (const id of ["space", "line", "block", "hidden", "unselectable", "language", "generated"]) {
    assert.deepEqual((await tap("#" + id + " strong")).candidates, ["makers"], id);
  }

  await page.evaluate(() => {
    document.body.innerHTML = '<style>p { font:18px monospace; text-align:start }' +
      '#soft-wrap { width:3.2ch; word-break:break-all; line-height:2.3 }</style>' +
      '<p id="wide-gap"><span>law</span><strong style="margin-left:2em">makers</strong></p>' +
      '<p id="soft-wrap"><span>law</span><strong>makers</strong></p>' +
      '<p id="rtl" dir="rtl"><span>של</span><strong>ום</strong></p>' +
      '<p id="vertical" style="writing-mode:vertical-rl"><span>law</span><strong>makers</strong></p>' +
      '<p id="vertical-gap" style="writing-mode:vertical-rl"><span>law</span>' +
      '<strong style="margin-inline-start:2em">makers</strong></p>' +
      '<p id="spacing-change"><span>law</span><strong>makers</strong></p>';
  });
  const edges = await page.evaluate(() => {
    function edge(selector, end) {
      const node = document.querySelector(selector).firstChild;
      const offset = end ? node.length - 1 : 0;
      const range = document.createRange();
      range.setStart(node, offset);
      range.setEnd(node, offset + 1);
      return range.getBoundingClientRect().toJSON();
    }
    return Object.fromEntries(["wide-gap", "soft-wrap", "rtl", "vertical", "vertical-gap"].map(id =>
      [id, [edge("#" + id + " span", true), edge("#" + id + " strong", false)]]));
  });
  assert.ok(edges["wide-gap"][1].left - edges["wide-gap"][0].right >= 35);
  assert.ok(edges["soft-wrap"][1].top >= edges["soft-wrap"][0].bottom);
  assert.ok(edges.rtl[1].right <= edges.rtl[0].left + 1);
  assert.ok(edges["vertical-gap"][1].top - edges["vertical-gap"][0].bottom >= 35);

  for (const id of ["wide-gap", "vertical-gap"]) {
    for (const [part, text] of [["span", "law"], ["strong", "makers"]]) {
      const result = await tap("#" + id + " " + part);
      assert.deepEqual(result.candidates, [text], id);
      assert.equal(result.dictionaryContext.text, text);
      assert.deepEqual(await page.evaluate(({ unit, text }) => {
        const name = "browlingo-dictionary-selection";
        browlingoShowDictionarySelection(unit, 1, [[0, text.length]], text);
        const marked = [...CSS.highlights.get(name)].map(range => range.toString());
        browlingoShowDictionarySelection(unit, 1, [[0, 9]], "lawmakers");
        return [marked, CSS.highlights.has(name)];
      }, result.dictionaryContext), [[text], false]);
    }
  }
  for (const [id, text] of [["soft-wrap", "lawmakers"], ["rtl", "שלום"], ["vertical", "lawmakers"]]) {
    for (const part of ["span", "strong"]) {
      const result = await tap("#" + id + " " + part, 0);
      assert.deepEqual(result.candidates, [text], id);
      assert.equal(result.dictionaryContext.text, text);
      const ranges = await page.evaluate(({ unit, text }) => {
        browlingoShowDictionarySelection(unit, 1, [[0, text.length]], text);
        return [...CSS.highlights.get("browlingo-dictionary-selection")].map(range => range.toString());
      }, result.dictionaryContext);
      assert.equal(ranges.length, 2);
      assert.equal(ranges.join(""), text);
    }
  }

  const beforeSpacingChange = await tap("#spacing-change strong");
  assert.equal(beforeSpacingChange.dictionaryContext.text, "lawmakers");
  assert.equal(await page.evaluate(({ unit }) => {
    document.querySelector("#spacing-change strong").style.marginLeft = "2em";
    browlingoShowDictionarySelection(unit, 1, [[0, 9]], "lawmakers");
    return CSS.highlights.has("browlingo-dictionary-selection");
  }, beforeSpacingChange.dictionaryContext), false);

  await page.evaluate(() => {
    document.body.innerHTML = '<style id="layout-rules">p { font:18px monospace; text-align:start }</style>' +
      '<p id="small-shift"><span>bruis</span><strong style="position:relative;top:-1px">ing</strong></p>' +
      '<p id="relative-gap"><span>law</span><strong style="position:relative;left:36px">makers</strong></p>' +
      '<p id="shifted-row"><span>law</span><strong style="position:relative;top:24px">makers</strong></p>' +
      '<p id="out-of-flow" style="position:relative"><span>law</span>' +
      '<strong style="position:absolute">makers</strong></p>' +
      '<p id="intrinsic" style="width:max-content"><a href="#target"><span>law</span><strong>makers</strong></a></p>' +
      '<p id="fixed" style="width:250px"><span>law</span><strong>makers</strong></p>';
  });
  for (const part of ["span", "strong"]) {
    const lookup = await tap("#small-shift " + part);
    assert.deepEqual(lookup.candidates, ["bruising"]);
    assert.deepEqual(await page.evaluate(({ unit }) => {
      browlingoShowDictionarySelection(unit, 1, [[0, 8]], "bruising");
      return [...CSS.highlights.get("browlingo-dictionary-selection")].map(range => range.toString());
    }, lookup.dictionaryContext), ["bruis", "ing"]);
  }
  for (const id of ["relative-gap", "shifted-row", "out-of-flow"]) {
    assert.deepEqual((await tap("#" + id + " strong")).candidates, ["makers"], id);
  }

  for (const [id, changesSize] of [["intrinsic", true], ["fixed", false]]) {
    const lookup = await tap("#" + id + " strong");
    assert.equal(lookup.dictionaryContext.text, "lawmakers");
    const layout = await page.evaluate(async ({ id, unit }) => {
      const name = "browlingo-dictionary-selection";
      browlingoShowDictionarySelection(unit, 1, [[0, 9]], "lawmakers");
      // Deliver the observer's initial notification before inserting a CSSOM-only rule.
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      const marked = [...CSS.highlights.get(name)].map(range => range.toString());
      const paragraph = document.querySelector("#" + id);
      const before = paragraph.getBoundingClientRect().width;
      const sheet = document.querySelector("#layout-rules").sheet;
      sheet.insertRule("#" + id + " strong { margin-left:36px }", sheet.cssRules.length);
      const after = paragraph.getBoundingClientRect().width;
      const prefix = paragraph.querySelector("span").getBoundingClientRect();
      const suffix = paragraph.querySelector("strong").getBoundingClientRect();
      return { marked, boxChange: after - before, gap: suffix.left - prefix.right };
    }, { id, unit: lookup.dictionaryContext.unit });
    assert.deepEqual(layout.marked, ["law", "makers"]);
    assert.ok(layout.gap >= 35);
    assert.equal(layout.boxChange >= 35, changesSize);
    if (!changesSize) {
      // A same-size CSSOM change has no dedicated event. A real viewport resize revalidates it.
      const size = page.viewportSize();
      await page.setViewportSize({ width: size.width - 1, height: size.height });
    }
    await page.waitForFunction(() => !CSS.highlights.has("browlingo-dictionary-selection"), null, { timeout: 5000 });
    assert.deepEqual((await tap("#" + id + " strong")).candidates, ["makers"]);
  }

  await page.evaluate(() => {
    document.body.innerHTML = '<p><a id="clipped" href="#clipped-target" style="clip-path:inset(0)">harbor</a></p>' +
      '<p><a id="clipped-neighbor" href="#clipped-target">law' +
      '<span style="clip-path:inset(0 100% 0 0)">makers</span></a></p>' +
      '<p style="visibility:hidden"><span id="visible-override" style="visibility:visible">cedar</span></p>' +
      '<p id="clipped-target">Destination</p>';
    window.clippedActivations = 0;
    document.querySelector("#clipped").addEventListener("click", () => clippedActivations++);
  });
  const clipped = await tap("#clipped");
  assert.deepEqual(clipped.candidates, ["harbor"]);
  assert.equal(clipped.dictionaryContext.text, "harbor");
  assert.equal(await page.evaluate(({ unit }) => {
    browlingoShowDictionarySelection(unit, 1, [[0, 6]], "harbor");
    return [...CSS.highlights.get("browlingo-dictionary-selection")].map(range => range.toString()).join();
  }, clipped.dictionaryContext), "harbor");

  // A clipped-out sibling is still a boundary even when both halves belong to the same link.
  const clippedNeighbor = await tap("#clipped-neighbor");
  assert.deepEqual(clippedNeighbor.candidates, ["law"]);
  assert.equal(clippedNeighbor.dictionaryContext.text, "law");
  assert.equal(await page.evaluate(({ unit }) => {
    browlingoShowDictionarySelection(unit, 1, [[0, 9]], "lawmakers");
    return CSS.highlights.has("browlingo-dictionary-selection");
  }, clippedNeighbor.dictionaryContext), false);

  const visibleOverride = await tap("#visible-override");
  assert.deepEqual(visibleOverride.candidates, ["cedar"]);
  assert.equal(visibleOverride.dictionaryContext.text, "cedar");

  await tapGlyph("#clipped", 1);
  await tapGlyph("#clipped", 1);
  await page.waitForURL("**#clipped-target", { timeout: 5000 });
  assert.equal(await page.evaluate(() => clippedActivations), 1);

  await page.evaluate(() => {
    document.body.innerHTML = '<p><a id="ruby" href="#target"><ruby>食<rt>た</rt></ruby>' +
      '<strong>べ</strong>なかった</a></p><p id="ruby-plain">食べなかった</p><p id="target">Destination</p>';
    window.linkActivations = 0;
    document.querySelector("#ruby").addEventListener("click", () => linkActivations++);
  });
  for (const [selector, offset] of [["#ruby ruby", 0], ["#ruby strong", 1]]) {
    const plain = await tap("#ruby-plain", offset);
    const result = await tap(selector, 0);
    assert.deepEqual(result.candidates, plain.candidates);
    assert.deepEqual(result.japanese, { text: "食べなかった", offset });
    const { unit, text } = result.dictionaryContext;
    assert.equal(text, "食べなかった");
    assert.deepEqual(await page.evaluate(({ unit, text }) => {
      browlingoShowDictionarySelection(unit, 1, [[0, text.length]], text);
      return [...CSS.highlights.get("browlingo-dictionary-selection")].map(range => range.toString());
    }, { unit, text }), ["食", "べ", "なかった"]);
  }
  await tapGlyph("#ruby ruby", 0);
  await tapGlyph("#ruby strong", 0);
  await page.waitForURL("**#target", { timeout: 5000 });
  assert.equal(await page.evaluate(() => linkActivations), 1);
}

async function verifyDynamic(page) {
  const result = await page.evaluate(async () => {
    const post = document.querySelector("#post");
    const tail = post.lastChild;
    const request = browlingoTranslation.capture("page", "before-change");
    const id = request.segments.find(segment => segment.text.includes("tide chart")).id;
    post.append(document.createTextNode(" Edited while translating."));
    const stale = browlingoTranslation.apply("before-change", [{ id, text: "Do not show" }], "parallel", "ja");
    const next = browlingoTranslation.capture("page", "updated");
    const outputs = next.segments.map(segment => ({ id: segment.id, text: "Keep if current" }));
    browlingoTranslation.apply("updated", outputs, "parallel", "ja");
    const lateReply = document.createElement("p");
    lateReply.textContent = "A reply added later.";
    document.querySelector("#reply .body").append(lateReply);
    await Promise.resolve();
    const hadTranslation = Boolean(testRoots.get(post.lastElementChild));
    const leavesNewReply = lateReply.firstChild === lateReply.lastChild && lateReply.textContent === "A reply added later.";
    tail.data = " after the edit.";
    await Promise.resolve();
    const unrelated = document.querySelector("#intro");
    const remains = Boolean(testRoots.get(unrelated.lastElementChild));
    const removed = !testRoots.get(post.lastElementChild) && tail.data === " after the edit.";
    browlingoTranslation.clear();
    return { stale, hadTranslation, leavesNewReply, removed, remains };
  });
  assert.deepEqual(result, { stale: { count: 0, partial: true }, hadTranslation: true, leavesNewReply: true, removed: true, remains: true });
}

async function verifyRefresh(page, style) {
  const result = await page.evaluate(async style => {
    const api = browlingoTranslation;
    const outputs = capture => capture.segments.map(({ id, text }) => ({ id, text: "[Fixture ja] " + text }));
    const post = document.querySelector("#post");
    const link = document.querySelector("#post-link");
    const reply = document.querySelector("#reply-text");
    const initial = api.capture("page", "initial");
    api.apply("initial", outputs(initial), style, "ja");
    const previousReplyHost = reply.lastElementChild;
    const previousPostHost = post.lastElementChild;
    document.querySelector("#update-thread").click();
    await Promise.resolve();
    document.querySelector("#discussion").scrollIntoView();
    await new Promise(requestAnimationFrame);
    const scroll = scrollY;
    // If translation fails before apply, the next explicit refresh can capture the same changes.
    const interrupted = api.capture("page", "interrupted-refresh", true);
    const retainedAfterInterruption = reply.lastElementChild === previousReplyHost;
    const firstRefresh = api.capture("page", "first-refresh", true);
    const discardedInterrupted = api.apply("interrupted-refresh", outputs(interrupted), style, "ja");
    post.querySelector("em").nextSibling.data = " after the evening rain.";
    await Promise.resolve();
    const outdated = api.apply("first-refresh", outputs(firstRefresh), style, "ja");
    const stalePostAbsent = !post.contains(previousPostHost) && !testRoots.has(post.lastElementChild);
    const nextRefresh = api.capture("page", "next-refresh", true);
    const update = api.apply("next-refresh", outputs(nextRefresh), style, "ja");
    const position = scrollY;
    const translatedPost = testRoots.get(post.lastElementChild).textContent;
    const newReply = document.querySelector("#message-body article:last-of-type p");
    const translatedReply = testRoots.get(newReply.lastElementChild).textContent;
    const retained = reply.lastElementChild === previousReplyHost;
    const hidden = reply.innerText.trim() === "";
    const preservedLink = document.querySelector("#post-link") === link && link.getAttribute("href") === "#structure";
    const notifications = messages.filter(message => typeof message === "string");
    api.clear();
    return { interrupted: interrupted.segments, retry: firstRefresh.segments, retainedAfterInterruption,
      discardedInterrupted, first: firstRefresh.segments.map(({text}) => text), next: nextRefresh.segments.map(({text}) => text),
      initialCount: initial.segments.length, outdated, update, stalePostAbsent, retained, hidden,
      preservedLink, notifications, scroll, position, translatedPost, translatedReply,
      cleared: reply.innerText === "The lower trail is still dry." && newReply.innerText === "The cedar bridge is open again." };
  }, style);
  assert.deepEqual(result.first, ["The tide chart makes a big difference after tonight's rain.", "The cedar bridge is open again."]);
  assert.deepEqual(result.interrupted, result.retry);
  assert.deepEqual(result.discardedInterrupted, { count: 0, partial: true });
  assert.ok(result.retainedAfterInterruption);
  assert.deepEqual(result.next, ["The tide chart makes a big difference after the evening rain."]);
  assert.equal(result.outdated.changed, true);
  assert.ok(!result.update.changed && result.stalePostAbsent);
  assert.equal(result.update.count, result.initialCount + 1);
  assert.equal(result.translatedPost, "[Fixture ja] The tide chart makes a big difference after the evening rain.");
  assert.equal(result.translatedReply, "[Fixture ja] The cedar bridge is open again.");
  assert.deepEqual(result.notifications, ["initial"]);
  assert.ok(result.retained && result.preservedLink && result.cleared);
  assert.equal(result.hidden, style === "translationOnly");
  assert.ok(result.scroll > 0 && Math.abs(result.scroll - result.position) <= 1);
}

async function verifyContrastFloor(page) {
  const opacity = await page.evaluate(() => {
    const source = document.createElement("p");
    source.style.cssText = "color:#737373;background:#fff";
    source.textContent = "Text with limited contrast.";
    document.body.prepend(source);
    const captured = browlingoTranslation.capture("page", "contrast");
    const {id} = captured.segments.find(item => item.text === source.textContent);
    browlingoTranslation.apply("contrast", [{id, text: "No contrast loss"}], "parallel", "ja");
    return getComputedStyle(testRoots.get(source.lastElementChild).firstElementChild).opacity;
  });
  assert.equal(opacity, "1");
}

async function captureScreenshots(page, theme, directory) {
  fs.mkdirSync(directory, { recursive: true });
  await page.evaluate(() => {
    const request = browlingoTranslation.capture("page", "screenshots");
    const outputs = request.segments.map(({ id, text }) => ({ id, text: "[Fixture ja] " + text }));
    browlingoTranslation.apply("screenshots", outputs, "parallel", "ja");
  });
  for (const [name, selector] of [["paragraph", null], ["structure", "#structure"], ["discussion", "#discussion"]]) {
    if (selector) await page.locator(selector).evaluate(element => element.scrollIntoView({block: "start"}));
    await page.screenshot({ path: path.join(directory, theme + "-" + name + ".png") });
  }
}

(async () => {
  const browser = await webkit.launch();
  try {
    for (const theme of ["light", "dark"]) {
      const page = await open(browser, theme);
      await verifyBilingual(page);
      await verifySelectionAndRestoredGestures(page);
      await page.close();
      if (process.env.BROWLINGO_WEBKIT_SCREENSHOTS) {
        const screenshots = await open(browser, theme);
        await captureScreenshots(screenshots, theme, process.env.BROWLINGO_WEBKIT_SCREENSHOTS);
        await screenshots.close();
      }
    }
    const inline = await open(browser, "light", "https://translation.test/TestEnglishInflectionPage.html");
    await verifyInlineLookup(inline);
    await inline.close();
    const dynamic = await open(browser, "light");
    await verifyDynamic(dynamic);
    await verifyContrastFloor(dynamic);
    for (const style of ["parallel", "translationOnly"]) {
      const page = await open(browser, "light");
      await verifyRefresh(page, style);
      await page.close();
    }
    console.log("Mobile WebKit " + browser.version() + " passed light/dark semantic placement, selection, restoration, inline lookup, gestures and stale-response checks.");
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
