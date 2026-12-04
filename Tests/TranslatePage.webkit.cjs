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

async function open(browser, colorScheme) {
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
  await page.goto(pageURL);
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
    const dynamic = await open(browser, "light");
    await verifyDynamic(dynamic);
    await verifyContrastFloor(dynamic);
    for (const style of ["parallel", "translationOnly"]) {
      const page = await open(browser, "light");
      await verifyRefresh(page, style);
      await page.close();
    }
    console.log("Mobile WebKit " + browser.version() + " passed light/dark semantic placement, selection, restoration, gestures and stale-response checks.");
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
