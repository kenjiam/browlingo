import UIKit
import XCTest

final class BrowlingoUITests: XCTestCase {
    private var libraryID = UUID().uuidString

    @MainActor
    private func startApp(language: String? = nil, servePacks: Bool = true, wordIndex: Bool = false,
                          restoredPage: String? = nil, translation: Bool = false, textImport: Bool = false,
                          dictionaryPicker: Bool = false, legacyEPUB: Bool = false, browserEdges: Bool = false,
                          appLanguage: String = "en") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "-AppleLanguages", "(\(appLanguage))",
                               "-AppleLocale", appLanguage == "ja" ? "ja_JP" : "en_US"]
        app.launchEnvironment["BROWLINGO_TEST_LIBRARY"] = libraryID
        if textImport { app.launchEnvironment["BROWLINGO_TEST_TEXT_IMPORT"] = "1" }
        if dictionaryPicker { app.launchEnvironment["BROWLINGO_TEST_DICTIONARY_PICKER"] = "1" }
        if legacyEPUB { app.launchEnvironment["BROWLINGO_TEST_LEGACY_EPUB"] = "1" }
        if browserEdges { app.launchEnvironment["BROWLINGO_TEST_BROWSER_EDGES"] = "1" }
        if translation { app.launchEnvironment["BROWLINGO_TEST_TRANSLATE"] = "1" }
        if wordIndex { app.launchEnvironment["BROWLINGO_TEST_WORD_INDEX"] = "1" }
        if restoredPage != nil { app.launchEnvironment["BROWLINGO_TEST_RESTORE_BROWSER"] = "1" }
        if let language {
            app.launchEnvironment["BROWLINGO_TEST_LANGUAGE"] = language
            if servePacks {
                do {
                    let root = try XCTUnwrap(Bundle(for: BrowlingoUITests.self).resourceURL)
                        .appendingPathComponent("IndependentLanguagePacks", isDirectory: true)
                    let catalog = try Data(contentsOf: root.appendingPathComponent("catalog.json"))
                    let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: catalog) as? [String: Any])
                    let releases = try XCTUnwrap(metadata["packs"] as? [[String: Any]])
                    let release = try XCTUnwrap(releases.first { $0["language"] as? String == language })
                    let revision = try XCTUnwrap(release["revision"] as? Int)
                    let digest = try XCTUnwrap(release["sha256"] as? String)
                    let filename = "\(language)-r\(revision)-\(digest).json"
                    let pack = try Data(contentsOf: root.appendingPathComponent(filename))
                    app.launchEnvironment["BROWLINGO_TEST_PACK_CATALOG"] = catalog.base64EncodedString()
                    app.launchEnvironment["BROWLINGO_TEST_PACK_\(language.uppercased())"] = pack.base64EncodedString()
                } catch {
                    XCTFail("Missing independent language pack fixture: \(error)")
                }
            }
        }
        app.launch()
        let title = switch language {
        case "ja": "Japanese reading fixture"
        case "en": "English inflection fixture"
        default: "Reading fixture"
        }
        let fixtureTitle = browserEdges ? "Browser edge fixture" :
            (translation ? "Translation fixture" : wordIndex ? "Study word fixture" : title)
        let expectedTitle = restoredPage ?? fixtureTitle
        XCTAssertTrue(app.webViews.staticTexts[expectedTitle].waitForExistence(timeout: 35),
                      "Browser did not display \(expectedTitle) after launch.")
        return app
    }

    @MainActor
    func testBrowserPublicEdgeExperiment() throws {
        let app = startApp(browserEdges: true)
        let tools = app.buttons["browser.page-tools"]
        let web = app.webViews.firstMatch
        let metrics = app.staticTexts["browser.edge-metrics"]
        let first = web.buttons["First content button"]
        let heading = web.staticTexts["Browser edge fixture"]
        let footer = web.textFields["Fixed footer field"]

        func command(_ label: String, surface: Bool = false) {
            tools.tap()
            let experiment = app.buttons["Browser edge experiment"]
            XCTAssertTrue(experiment.waitForExistence(timeout: 5))
            experiment.tap()
            if surface { app.buttons["Fixture surface"].tap() }
            app.buttons[label].tap()
        }

        func pageState(_ value: String) throws -> [String: Any] {
            let range = try XCTUnwrap(value.range(of: " JS="))
            let data = Data(value[range.upperBound...].utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        @discardableResult
        func sample(_ name: String, top: String? = nil, bottom: String? = nil)
            throws -> (value: String, page: [String: Any], pixels: [[Int]], ink: (bright: Int, dark: Int)) {
            let previous = metrics.exists ? metrics.label : ""
            command("Measure edge fixture")
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                metrics.exists && metrics.label.hasPrefix("mode=") && metrics.label != previous
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
            let value = metrics.label
            if let top { XCTAssertTrue(value.contains("edgeTop=\(top) "), "\(name) \(value)") }
            if let bottom { XCTAssertTrue(value.contains("edgeBottom=\(bottom) "), "\(name) \(value)") }
            let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
            let pixels = try edgePixelSamples(image)
            let ink = try edgeStatusInk(image)
            print("BROWSER EDGE \(name) \(value) tabBar=\(app.tabBars.firstMatch.frame) pixels=\(pixels) statusInk=\(ink)")
            attach("edge-acceptance-\(name)")
            return (value, try pageState(value), pixels, ink)
        }

        func checkFirst(_ state: [String: Any]) throws {
            let scroll = try XCTUnwrap(state["scroll"] as? [Double])
            let headingBounds = try XCTUnwrap(state["heading"] as? [Any])
            let fixedBounds = try XCTUnwrap(state["top"] as? [Any])
            XCTAssertEqual(scroll[1], 0, accuracy: 1)
            XCTAssertGreaterThan(try XCTUnwrap(headingBounds[1] as? Double),
                                 try XCTUnwrap(fixedBounds[3] as? Double))
            XCTAssertTrue(heading.isHittable)
            XCTAssertTrue(first.isHittable)
        }

        func keyboard(_ prefix: String) throws {
            let before = try sample("\(prefix)-footer-before-keyboard")
            XCTAssertTrue(footer.isHittable)
            let beforeFrame = footer.frame
            footer.tap()
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))

            func keyboardState(_ event: String) throws -> [String: Any] {
                let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    metrics.exists && metrics.label.contains("trigger=keyboard-\(event)")
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 5), .completed)
                print("BROWSER EDGE \(prefix)-keyboard-\(event) \(metrics.label)")
                attach("edge-acceptance-\(prefix)-keyboard-\(event)")
                return try pageState(metrics.label)
            }

            let open = try keyboardState("open")
            XCTAssertEqual(open["focus"] as? String, "footer-field")
            let done = keyboard.buttons["Done"]
            if done.exists { done.tap() } else { app.typeText("\n") }
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
            let closed = try keyboardState("closed")
            let originalViewport = try XCTUnwrap(before.page["viewport"] as? [Double])
            let openViewport = try XCTUnwrap(open["viewport"] as? [Double])
            let closedViewport = try XCTUnwrap(closed["viewport"] as? [Double])
            XCTAssertLessThan(openViewport[3], originalViewport[3])
            XCTAssertEqual(closedViewport[3], originalViewport[3], accuracy: 4)
            XCTAssertTrue(footer.isHittable)
            XCTAssertEqual(footer.frame.minY, beforeFrame.minY, accuracy: 4)
        }

        command("Baseline viewport")
        command("Fixture top", surface: true)
        try checkFirst(sample("baseline-top").page)
        command("Fixture bottom", surface: true)
        try keyboard("baseline")

        command("Paired viewport")
        command("Fixture changed", surface: true)
        let solid = try sample("native-solid")
        command("Fixture mixed", surface: true)
        try sample("native-gradient")
        command("Probe under-page color")
        try sample("native-gradient-under-page-color")
        command("Restore under-page color")
        command("Show native top effect")
        try sample("native-gradient-show-effect")

        command("Guarded viewport")
        command("Fixture plain", surface: true)
        XCTAssertTrue(first.isHittable)
        first.tap()
        let plain = try sample("plain", top: "automatic", bottom: "automatic")
        XCTAssertEqual((plain.page["first"] as? [Any])?.last as? Bool, true)

        command("Fixture top", surface: true)
        let top = try sample("top", top: "pinned", bottom: "automatic")
        try checkFirst(top.page)
        XCTAssertGreaterThan(top.ink.bright, top.ink.dark + 12, "The dark blue pin requires light status ink.")
        let topControl = web.buttons["Top fixed control"]
        XCTAssertTrue(topControl.isHittable)
        topControl.tap()
        XCTAssertEqual((try sample("top-pressed").page["top"] as? [Any])?.last as? Bool, true)

        command("Fixture light-top", surface: true)
        let light = try sample("light-pin", top: "pinned", bottom: "automatic")
        XCTAssertGreaterThan(light.ink.dark, light.ink.bright + 12, "The pale pin requires dark status ink.")
        command("Fixture changed", surface: true)
        try sample("solid-before-gradient", top: "pinned", bottom: "automatic")
        command("Fixture mixed", surface: true)
        let mixed = try sample("gradient", bottom: "automatic")
        XCTAssertFalse(mixed.value.contains("edgeTop=pinned "))
        XCTAssertNotEqual(mixed.pixels[0], solid.pixels[0], "Chrome still paints the previous solid header color.")
        command("Fixture plain", surface: true)
        try sample("removed", top: "automatic", bottom: "automatic")

        command("Fixture both", surface: true)
        let bottomControl = web.buttons["Bottom fixed control"]
        XCTAssertTrue(bottomControl.isHittable)
        bottomControl.tap()
        let both = try sample("both", top: "pinned", bottom: "pinned")
        XCTAssertEqual((both.page["bottom"] as? [Any])?.last as? Bool, true)
        command("Fixture mixed-bottom", surface: true)
        let mixedBottom = try sample("gradient-bottom", top: "pinned")
        XCTAssertFalse(mixedBottom.value.contains("edgeBottom=pinned "))
        XCTAssertNotEqual(mixedBottom.pixels[7], both.pixels[7])

        command("Fixture sticky", surface: true)
        try sample("sticky-before", top: "automatic", bottom: "automatic")
        let drag = web.coordinate(withNormalizedOffset: CGVector(dx: 0.89, dy: 0.83))
        drag.press(forDuration: 0.08, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: -550)),
                   withVelocity: .slow, thenHoldForDuration: 0.2)
        let sticky = try sample("sticky-engaged", top: "pinned", bottom: "automatic")
        let stickyRect = try XCTUnwrap(sticky.page["sticky"] as? [Any])
        XCTAssertEqual(try XCTUnwrap(stickyRect[1] as? Double), 0, accuracy: 1)

        let last = web.buttons["Last content button"]
        for _ in 0..<5 {
            if last.isHittable { break }
            web.swipeUp(velocity: .fast)
        }
        web.swipeUp(velocity: .slow)
        XCTAssertTrue(last.isHittable)
        last.tap()
        let released = try sample("sticky-released-last", top: "automatic", bottom: "automatic")
        XCTAssertEqual((released.page["last"] as? [Any])?.last as? Bool, true)
        let releasedRect = try XCTUnwrap(released.page["sticky"] as? [Any])
        XCTAssertLessThan(try XCTUnwrap(releasedRect[3] as? Double), 0)
        let endingView = try XCTUnwrap(released.page["viewport"] as? [Double])
        XCTAssertEqual(endingView[5] + endingView[3], try XCTUnwrap(released.page["documentHeight"] as? Double),
                       accuracy: 3)

        command("Fixture bottom", surface: true)
        try keyboard("guarded")
        command("Fixture plain", surface: true)

        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.frame.width > app.frame.height && web.frame.width > web.frame.height
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 10), .completed)
        try sample("landscape", top: "automatic", bottom: "automatic")
        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.height > app.frame.width }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 10), .completed)

        web.links["Fixture destination"].tap()
        XCTAssertTrue(web.staticTexts["Linked destination"].waitForExistence(timeout: 8))
        app.buttons["Back"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        try sample("after-back", top: "automatic", bottom: "automatic")

        command("Fixture top", surface: true)
        tools.tap()
        app.buttons["browser.tabs-command"].tap()
        XCTAssertTrue(app.buttons["browser.new-tab"].waitForExistence(timeout: 8))
        app.buttons["browser.new-tab"].tap()
        XCTAssertTrue(app.staticTexts["Open a website"].waitForExistence(timeout: 8))
        enterFixtureAddress("TestDestination.html", in: app)
        XCTAssertTrue(web.staticTexts["Linked destination"].waitForExistence(timeout: 8))
        tools.tap()
        app.buttons["browser.tabs-command"].tap()
        let original = app.buttons["Browser edge fixture"].firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        original.tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        try sample("after-tab-switch", top: "pinned", bottom: "automatic")

        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 12))
        attach("edge-acceptance-settings")
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        command("Fixture plain", surface: true)
        switchBrowserMode(in: app)
        let word = web.staticTexts["cedar"]
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        let plainWordWidth = word.frame.width
        let popup = lookupCard(in: app)

        func checkLookup() {
            XCTAssertTrue(word.isHittable)
            word.tap()
            XCTAssertTrue(popup.waitForExistence(timeout: 8))
            XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 8))
            XCTAssertTrue(popup.staticTexts["cedar"].exists)
            XCTAssertFalse(popup.frame.intersects(word.frame), "The dictionary card covered the source word.")
            let sourceGap = min(abs(popup.frame.maxY - word.frame.minY), abs(popup.frame.minY - word.frame.maxY))
            XCTAssertLessThan(sourceGap, 35, "The dictionary card was displaced from the tapped word.")
            attach("edge-acceptance-lookup")
            popup.buttons["lookup.close"].tap()
            XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        }

        checkLookup()
        web.pinch(withScale: 1.7, velocity: 1)
        let zoomed = try sample("zoomed")
        let view = try XCTUnwrap(zoomed.page["viewport"] as? [Double])
        XCTAssertGreaterThan(view[6], 1.15)
        XCTAssertGreaterThan(word.frame.width, plainWordWidth * 1.1)
        checkLookup()
    }

    @MainActor
    private func edgeStatusInk(_ image: CGImage) throws -> (bright: Int, dark: Int) {
        let rect = CGRect(x: Double(image.width) * 0.14, y: Double(image.height) * 0.027,
                          width: Double(image.width) * 0.13, height: Double(image.height) * 0.019).integral
        let crop = try XCTUnwrap(image.cropping(to: rect))
        let buffer = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8,
                                             bytesPerRow: 4 * crop.width, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        buffer.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        let bytes = try XCTUnwrap(buffer.data).assumingMemoryBound(to: UInt8.self)
        var bright = 0
        var dark = 0
        for pixel in 0..<(crop.width * crop.height) {
            let channels = (0..<3).map { bytes[4 * pixel + $0] }
            if channels.allSatisfy({ $0 > 218 }) { bright += 1 }
            if channels.allSatisfy({ $0 < 25 }) { dark += 1 }
        }
        return (bright, dark)
    }

    @MainActor
    private func edgePixelSamples(_ image: CGImage) throws -> [[Int]] {
        let fractions: [(CGFloat, CGFloat)] = [(0.10, 0.024), (0.85, 0.024), (0.11, 0.047), (0.86, 0.047),
                                               (0.10, 0.965), (0.85, 0.965), (0.10, 0.985), (0.85, 0.985)]
        return try fractions.map { x, y in
            let sample = CGRect(x: x * CGFloat(image.width), y: y * CGFloat(image.height), width: 4, height: 4).integral
            let crop = try XCTUnwrap(image.cropping(to: sample))
            let buffer = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            buffer.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let bytes = try XCTUnwrap(buffer.data).assumingMemoryBound(to: UInt8.self)
            return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
        }
    }

    @MainActor
    func testTextImportPickerPreviewReviewAndRepeat() {
        let app = startApp(textImport: true)
        app.tabBars.buttons["Learning"].tap()
        createLanguageDeck("Phone Notes", tag: "en", in: app)
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "Phone Notes").waitForExistence(timeout: 5))

        let importer = app.buttons["learning.import-text"]
        XCTAssertTrue(importer.waitForExistence(timeout: 5))
        importer.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        // The system Files picker has exposed Cancel after the original eight-second wait on CI.
        XCTAssertTrue(cancel.waitForExistence(timeout: 20), "The native Files picker did not expose Cancel.")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))

        let fixture = app.buttons["Open test text file"]
        let due = app.staticTexts["learning.due"]
        fixture.tap()
        let confirm = app.buttons["text-import.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["text-import.counts"].label, "2 ready · 2 skipped")
        app.navigationBars["Import Text"].buttons["Cancel"].tap()
        XCTAssertTrue(fixture.waitForExistence(timeout: 5))
        XCTAssertEqual(due.label, "0 due")

        fixture.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        app.buttons["text-import.sentence"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Column 7")).firstMatch.tap()
        attach("learning-text-import-preview")
        confirm.tap()
        let done = app.alerts.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertTrue(app.alerts.staticTexts["2 imported · 0 duplicates skipped"].exists)
        attach("learning-text-import-results")
        done.tap()
        let review = app.buttons["learning.start-review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        review.tap()
        XCTAssertTrue(learningText(in: app, id: "review.term", label: "bank").waitForExistence(timeout: 5))
        app.buttons["review.show-answer"].tap()
        XCTAssertEqual(app.staticTexts["review.answer"].label, "川の岸")
        XCTAssertTrue(app.staticTexts["review.excerpt"].label.contains("stay here"))
        app.buttons["review.rating.good"].tap()
        XCTAssertTrue(app.staticTexts["review.next-date"].waitForExistence(timeout: 5))
        app.navigationBars["Phone Notes"].buttons.firstMatch.tap()

        XCTAssertTrue(fixture.waitForExistence(timeout: 5))
        XCTAssertEqual(due.label, "1 due")
        fixture.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        confirm.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertTrue(app.alerts.staticTexts["0 imported · 2 duplicates skipped"].exists)
        done.tap()
        XCTAssertTrue(fixture.waitForExistence(timeout: 5))
        XCTAssertEqual(due.label, "1 due")
    }

    @MainActor
    func testReaderOpensEPUBInSpineOrderAndSavesWordToReview() {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))

        openReader("readers.publications", in: app)
        let open = app.buttons["Open test EPUB"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.staticTexts["Window notes"].waitForExistence(timeout: 10))
        XCTAssertTrue(web.images["Sunlight through a workshop window"].exists)
        XCTAssertFalse(web.staticTexts["SCRIPT SHOULD NOT RUN"].exists)
        XCTAssertFalse(web.images["Remote illustration"].exists)
        XCTAssertFalse(web.links["Remote link"].exists)

        let cedar = web.staticTexts["cedar"]
        XCTAssertTrue(cedar.waitForExistence(timeout: 5))
        cedar.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).tap()
        let popup = lookupCard(in: app)
        guard text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5) else {
            XCTFail("A tap on cedar did not open its dictionary definition in the EPUB.")
            return
        }
        XCTAssertTrue(popup.buttons["lookup.expand"].exists)
        attach("reader-epub-dictionary")
        tapSaveWord(popup, language: "en", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        assertReaderHighlight(in: app)
        attach("reader-epub-highlights")

        app.buttons["reader.direction"].tap()
        app.buttons["Right to left"].tap()
        XCTAssertLessThan(app.buttons["Next page"].frame.midX, app.buttons["Previous page"].frame.midX)
        web.swipeRight()
        XCTAssertTrue(web.staticTexts["Harbor notes"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["reader.position"].label, "2 of 2")
        app.buttons["Previous page"].tap()
        XCTAssertTrue(web.staticTexts["Window notes"].waitForExistence(timeout: 5))
        let link = web.links["Go to the harbor"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        web.swipeUp()
        let linkVisible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: link)
        XCTAssertEqual(XCTWaiter.wait(for: [linkVisible], timeout: 5), .completed)
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        XCTAssertTrue(web.staticTexts["Harbor notes"].waitForExistence(timeout: 5))

        app.tabBars.buttons["Learning"].tap()
        let review = app.buttons["learning.start-review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        review.tap()
        XCTAssertTrue(learningText(in: app, id: "review.term", label: "cedar").waitForExistence(timeout: 5))
        app.buttons["review.show-answer"].tap()
        XCTAssertTrue(app.staticTexts["review.answer"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["review.excerpt"].exists)

        app.terminate()
        let relaunched = startApp()
        openReader("library.local.epub", in: relaunched)
        XCTAssertTrue(relaunched.webViews.firstMatch.staticTexts["Harbor notes"].waitForExistence(timeout: 10))
        XCTAssertEqual(relaunched.staticTexts["reader.position"].label, "2 of 2")
        XCTAssertLessThan(relaunched.buttons["Next page"].frame.midX, relaunched.buttons["Previous page"].frame.midX)
    }

    @MainActor
    func testEPUBLookupOverlayFollowsFontReflowScrollAndZoomAndClears() throws {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        openSettings(.assignments, in: app)
        chooseProfileOption(in: app, picker: "dictionary.language.Browlingo Test Dictionary", option: "English")

        openReader("readers.publications", in: app)
        app.buttons["Open test overlay EPUB"].tap()
        let web = app.webViews.firstMatch
        let word = web.staticTexts["cedar"]
        XCTAssertTrue(word.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["reader.highlights"].label, "Turn Word Highlights On")
        word.tap()
        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        let original = word.frame
        try assertEPUBLookupPaint(in: app, at: original, visible: true)

        let controls = app.buttons["reader.overlay-fixture-controls"]
        controls.tap()
        app.buttons["Load fixture font"].tap()
        let reflow = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in word.frame.minX > original.maxX + 8 }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [reflow], timeout: 5), .completed)
        let reflowed = word.frame
        XCTAssertEqual(reflowed.minY, original.minY, accuracy: 3)
        try assertEPUBLookupPaint(in: app, at: reflowed, visible: true)
        try assertEPUBLookupPaint(in: app, at: original, visible: false)

        // Start above the compact card and wait for the WebView to move.
        let start = web.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.55))
        for _ in 0..<2 where word.frame.minY >= reflowed.minY - 30 {
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -72)),
                        withVelocity: .slow, thenHoldForDuration: 0.25)
            let moved = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in word.frame.minY < reflowed.minY - 30 }, object: nil
            )
            if XCTWaiter.wait(for: [moved], timeout: 2) == .completed { break }
        }
        let scrolled = word.frame
        XCTAssertLessThan(scrolled.minY, reflowed.minY - 30)
        try assertEPUBLookupPaint(in: app, at: scrolled, visible: true)

        controls.tap()
        app.buttons["Zoom fixture page"].tap()
        let zoom = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in word.frame.height > scrolled.height * 1.12 }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [zoom], timeout: 5), .completed)
        let zoomed = word.frame
        try assertEPUBLookupPaint(in: app, at: zoomed, visible: true)

        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        try assertEPUBLookupPaint(in: app, at: zoomed, visible: false)
    }

    @MainActor
    private func assertEPUBLookupPaint(in app: XCUIApplication, at glyphs: CGRect, visible: Bool,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(4)
        var native = 0
        var authored = 0
        repeat {
            let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage, file: file, line: line)
            let scale = CGFloat(screen.width) / app.frame.width
            let rect = glyphs.insetBy(dx: 2, dy: 1).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let pixels = try XCTUnwrap(screen.cropping(to: rect), "Fixture word is outside the screen.", file: file, line: line)
            let rgba = try XCTUnwrap(CGContext(data: nil, width: pixels.width, height: pixels.height,
                                              bitsPerComponent: 8, bytesPerRow: pixels.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                                     file: file, line: line)
            rgba.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
            let bytes = try XCTUnwrap(rgba.data, file: file, line: line).assumingMemoryBound(to: UInt8.self)
            native = 0
            authored = 0
            for offset in stride(from: 0, to: rgba.bytesPerRow * pixels.height, by: 4) {
                let red = Int(bytes[offset]), green = Int(bytes[offset + 1]), blue = Int(bytes[offset + 2])
                if blue > red + 30, blue > green + 15, red > 95, green > 130 { native += 1 }
                if red > 200, blue > 200, green < 120 { authored += 1 }
            }
            XCTAssertLessThan(authored, 3, "The author CSS painted the EPUB lookup range.", file: file, line: line)
            if visible ? native >= max(30, pixels.width * pixels.height / 5) : native < 3 { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTFail("Expected native paint visible=\(visible) at \(glyphs), found \(native) pixels.", file: file, line: line)
    }

    @MainActor
    func testReaderResumesEPUBTextAfterClosingAndRelaunching() {
        let app = startApp(legacyEPUB: true)
        openReader("readers.publications", in: app)
        app.buttons["Open test EPUB"].tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.staticTexts["Window notes"].waitForExistence(timeout: 10))
        app.buttons["reader.direction"].tap()
        app.buttons["Right to left"].tap()
        app.buttons["Next page"].tap()

        let chapter = web.staticTexts["Harbor notes"]
        let marker = web.staticTexts["The brass bell"]
        XCTAssertTrue(chapter.waitForExistence(timeout: 5))
        XCTAssertFalse(marker.isHittable)
        for _ in 0..<5 {
            if marker.isHittable && !chapter.isHittable { break }
            web.swipeUp(velocity: .slow)
        }
        guard marker.isHittable, !chapter.isHittable else {
            XCTFail("The reader did not reach the text below the chapter start.")
            return
        }
        let readingY = marker.frame.midY - web.frame.minY

        app.navigationBars.buttons.firstMatch.tap()
        openReader("library.local.epub", in: app)
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: marker)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 8), .completed)
        XCTAssertTrue(web.frame.contains(CGPoint(x: marker.frame.midX, y: marker.frame.midY)))
        XCTAssertEqual(marker.frame.midY - web.frame.minY, readingY, accuracy: 95)

        app.tabBars.buttons["Learning"].tap()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(marker.isHittable)

        app.terminate()
        let relaunched = startApp()
        openReader("library.local.epub", in: relaunched)
        let reopenedWeb = relaunched.webViews.firstMatch
        let reopenedMarker = reopenedWeb.staticTexts["The brass bell"]
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: reopenedMarker)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 8), .completed)
        XCTAssertTrue(reopenedWeb.frame.contains(CGPoint(x: reopenedMarker.frame.midX, y: reopenedMarker.frame.midY)))
        XCTAssertEqual(reopenedMarker.frame.midY - reopenedWeb.frame.minY, readingY, accuracy: 95)
        XCTAssertFalse(reopenedWeb.staticTexts["Harbor notes"].isHittable)
        XCTAssertEqual(relaunched.staticTexts["reader.position"].label, "2 of 2")
        XCTAssertLessThan(relaunched.buttons["Next page"].frame.midX, relaunched.buttons["Previous page"].frame.midX)
        attach("reader-epub-resumed-text")

        relaunched.navigationBars.buttons.firstMatch.tap()
        let ebooks = relaunched.descendants(matching: .any).matching(identifier: "library.local.epub")
        XCTAssertEqual(ebooks.count, 2)
        ebooks.element(boundBy: 1).tap()
        let legacyChapter = reopenedWeb.staticTexts["Harbor notes"]
        XCTAssertTrue(legacyChapter.waitForExistence(timeout: 10))
        XCTAssertTrue(legacyChapter.isHittable)
        XCTAssertFalse(reopenedMarker.isHittable)
        XCTAssertEqual(relaunched.staticTexts["reader.position"].label, "2 of 2")
        XCTAssertGreaterThan(relaunched.buttons["Next page"].frame.midX, relaunched.buttons["Previous page"].frame.midX)
    }

    @MainActor
    func testReaderOpensMokuroAndLooksUpVerticalOCRText() {
        let app = startApp(language: "ja")
        installPack(in: app, code: "ja", language: "Japanese")
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Japanese Fixture"].waitForExistence(timeout: 10))
        openSettings(.assignments, in: app)
        chooseProfileOption(in: app, picker: "dictionary.language.Browlingo Japanese Fixture", option: "Japanese")

        openReader("readers.publications", in: app)
        let open = app.buttons["Open test Mokuro"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let web = app.webViews.firstMatch
        let image = web.images["Manga page 1"]
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        // The center of 来 in the delivered 1000 × 760 panel is (772.5, 329.5).
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.7725, dy: 329.5 / 760)).tap()
        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "To arrive where the speaker is.").waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["来る"].exists)
        attach("reader-mokuro-vertical-dictionary")
        tapSaveWord(popup, language: "ja", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        // The OCR contains 来た while the saved headword is 来る; study highlights match literal terms.
        assertReaderHighlight(in: app, summary: "No saved words highlighted here.")
        attach("reader-mokuro-highlights")
        app.buttons["Next page"].tap()
        XCTAssertTrue(web.images["Manga page 2"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["reader.position"].label, "2 of 2")
    }

    @MainActor
    func testReadingModeLooksUpJapaneseInflectionFromStemAndSuffix() {
        let app = startApp(language: "ja")
        installPack(in: app, code: "ja", language: "Japanese")
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Japanese Fixture"].waitForExistence(timeout: 5))
        openSettings(.assignments, in: app)
        chooseProfileOption(in: app, picker: "dictionary.language.Browlingo Japanese Fixture", option: "Japanese")
        XCTAssertTrue(profilePicker(in: app, id: "dictionary.language.Browlingo Japanese Fixture", value: "Japanese")
            .waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)

        let popup = lookupCard(in: app)
        let standalone = app.webViews.staticTexts["行"]
        standalone.tap()
        XCTAssertTrue(text(in: popup, containing: "One line of written characters.").waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let negative = app.webViews.staticTexts["食べなかった"]
        XCTAssertTrue(negative.waitForExistence(timeout: 5))
        for offset in [CGFloat(0.18), CGFloat(0.75)] {
            negative.coordinate(withNormalizedOffset: CGVector(dx: offset, dy: 0.5)).tap()
            XCTAssertTrue(popup.staticTexts["食べる"].waitForExistence(timeout: 5))
            XCTAssertTrue(text(in: popup, containing: "To have something to eat.").exists)
            if offset == 0.75 { attach("reading-japanese-deinflection") }
            popup.buttons["Close definition"].tap()
            XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    func testEnglishPackIsDeliberateAndWorksAfterOfflineRelaunch() throws {
        let app = startApp(language: "en")
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo English Fixture"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        let went = app.webViews.staticTexts["went"]
        XCTAssertTrue(went.waitForExistence(timeout: 5))
        went.tap()
        let initial = lookupCard(in: app)
        XCTAssertTrue(initial.staticTexts["No definition found."].waitForExistence(timeout: 5))
        XCTAssertFalse(initial.staticTexts["go"].exists)

        installPack(in: app, code: "en", language: "English", capture: true)
        app.terminate()
        let offline = startApp(language: "en", servePacks: false)
        XCTAssertEqual(offline.buttons["browser.page-tools"].value as? String, "Browsing Mode")
        switchBrowserMode(in: offline)
        let source = offline.webViews.staticTexts["went"]
        source.tap()
        let popup = lookupCard(in: offline)
        XCTAssertTrue(popup.staticTexts["go"].waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "To set out from one place for another.").exists)
        XCTAssertTrue(source.exists)
        attach("reading-english-deinflection")
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        offline.webViews.staticTexts["became"].tap()
        XCTAssertTrue(popup.staticTexts["become"].waitForExistence(timeout: 5))
        XCTAssertTrue(popup.buttons["lookup.expand"].waitForExistence(timeout: 5))
        popup.buttons["lookup.expand"].tap()
        XCTAssertTrue(offline.navigationBars["Dictionary lookup"].waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "Example: Clear water becomes cloudy when chalk is stirred in.").exists)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(offline.navigationBars["Dictionary lookup"].waitForNonExistence(timeout: 5))
        popup.buttons["lookup.close"].tap()

        offline.webViews.staticTexts["world’s"].tap()
        XCTAssertTrue(popup.staticTexts["world"].waitForExistence(timeout: 5))
        popup.buttons["lookup.close"].tap()

        let phrase = offline.webViews.staticTexts["looked after"]
        phrase.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.5)).tap()
        XCTAssertTrue(popup.staticTexts["look after"].waitForExistence(timeout: 5))
        let phraseFrame = phrase.frame
        popup.buttons["lookup.expand"].tap()
        let details = offline.navigationBars["Dictionary lookup"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertLessThan(phraseFrame.maxY + 24, details.frame.minY,
                          "The tapped phrase should clear the sheet and its grabber.")
        let glossary = text(in: popup, containing: "harbor lantern")
        XCTAssertTrue(glossary.waitForExistence(timeout: 5))
        try tapGlossaryWord("harbor", in: glossary)
        XCTAssertTrue(text(in: popup, containing: "A coastal inlet used for mooring.").waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["harbor"].exists)
        XCTAssertLessThan(phraseFrame.maxY + 24, details.frame.minY)
        let sourceInDetails = popup.staticTexts["lookup.source-phrase"]
        XCTAssertFalse(sourceInDetails.exists)
        attach("reading-dictionary-details")
        let readingSheetTop = details.frame.minY
        let readingGrabber = details.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -9))
        readingGrabber.press(forDuration: 0.1, thenDragTo: readingGrabber.withOffset(CGVector(dx: 0, dy: -300)))
        XCTAssertTrue(sourceInDetails.waitForExistence(timeout: 5))
        XCTAssertEqual(sourceInDetails.label, "From the page: looked after")
        XCTAssertLessThan(details.frame.minY, phraseFrame.minY)
        let largeGrabber = details.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -9))
        largeGrabber.press(forDuration: 0.1, thenDragTo: largeGrabber.withOffset(CGVector(dx: 0, dy: 340)))
        XCTAssertTrue(sourceInDetails.waitForNonExistence(timeout: 5))
        XCTAssertEqual(details.frame.minY, readingSheetTop, accuracy: 3)
        popup.buttons["lookup.back"].tap()
        XCTAssertTrue(popup.staticTexts["look after"].waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "harbor lantern").exists)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(offline.navigationBars["Dictionary lookup"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(popup.buttons["lookup.expand"].waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["look after"].exists)
        let sourcePoint = CGPoint(x: phrase.frame.midX, y: phrase.frame.midY)
        XCTAssertFalse(popup.frame.contains(sourcePoint))
        XCTAssertEqual(sourcePoint.y, phraseFrame.midY, accuracy: 3)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let web = offline.webViews.firstMatch
        let longEntry = web.staticTexts["multipage"]
        for _ in 0..<5 {
            if longEntry.isHittable, web.frame.contains(CGPoint(x: longEntry.frame.midX, y: longEntry.frame.midY)) { break }
            web.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(longEntry.isHittable)
        let scrolledY = longEntry.frame.midY
        longEntry.tap()
        XCTAssertTrue(popup.staticTexts["multipage"].waitForExistence(timeout: 5))
        popup.buttons["lookup.expand"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        let initialSheetTop = details.frame.minY
        let grabber = details.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -9))
        grabber.press(forDuration: 0.1, thenDragTo: grabber.withOffset(CGVector(dx: 0, dy: -300)))
        XCTAssertLessThan(details.frame.minY, initialSheetTop - 160)

        let loadMore = popup.buttons["Load more definitions"]
        for _ in 0..<4 {
            if loadMore.isHittable { break }
            popup.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(loadMore.isHittable)
        loadMore.tap()
        let lastMeaning = text(in: popup, containing: "Practice meaning 09.")
        for _ in 0..<3 {
            if lastMeaning.isHittable { break }
            popup.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(lastMeaning.isHittable)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        XCTAssertTrue(popup.buttons["lookup.expand"].waitForExistence(timeout: 5))
        XCTAssertEqual(longEntry.frame.midY, scrolledY, accuracy: 3)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let finalParagraph = web.staticTexts["We looked after it."]
        for _ in 0..<3 { web.swipeUp(velocity: .fast) }
        XCTAssertTrue(finalParagraph.isHittable)
        let bottomFrame = finalParagraph.frame
        web.swipeUp(velocity: .fast)
        XCTAssertEqual(finalParagraph.frame.midY, bottomFrame.midY, accuracy: 0.5)
        finalParagraph.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).tap()
        XCTAssertTrue(popup.staticTexts["look after"].waitForExistence(timeout: 5))
        popup.buttons["lookup.expand"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(bottomFrame.minY, details.frame.minY, "The final paragraph sits beneath the sheet.")
        let bottomSource = popup.staticTexts["lookup.source-phrase"]
        XCTAssertTrue(bottomSource.waitForExistence(timeout: 5))
        XCTAssertTrue(bottomSource.isHittable)
        XCTAssertEqual(bottomSource.label, "From the page: We looked after it.")
        let lowerGlossary = text(in: popup, containing: "harbor lantern")
        XCTAssertTrue(lowerGlossary.waitForExistence(timeout: 5))
        try tapGlossaryWord("harbor", in: lowerGlossary)
        XCTAssertTrue(text(in: popup, containing: "A coastal inlet used for mooring.").waitForExistence(timeout: 5))
        XCTAssertTrue(bottomSource.isHittable)
        XCTAssertEqual(bottomSource.label, "From the page: We looked after it.")
        attach("reading-dictionary-bottom")
        popup.buttons["lookup.back"].tap()
        XCTAssertTrue(popup.staticTexts["look after"].waitForExistence(timeout: 5))
        XCTAssertEqual(bottomSource.label, "From the page: We looked after it.")
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        XCTAssertTrue(popup.buttons["lookup.expand"].waitForExistence(timeout: 5))
        XCTAssertFalse(bottomSource.exists)
        XCTAssertEqual(finalParagraph.frame.midY, bottomFrame.midY, accuracy: 0.5)
    }

    @MainActor
    func testEnglishLookupShowsPackStateAndKeepsExactSensesFirst() {
        let app = startApp(language: "en")
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo English Fixture"].waitForExistence(timeout: 10))
        installPack(in: app, code: "en", language: "English", activate: false)

        let installed = "This profile uses exact matches only. To use installed rules, choose a language under Settings → Inflected lookup."
        XCTAssertTrue(app.staticTexts[installed].waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        submitManualLookup("lawmakers", in: app)
        let popup = lookupCard(in: app)
        XCTAssertTrue(popup.staticTexts["No definition found."].waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts[installed].exists)
        app.buttons["page-tools.done"].tap()

        submitManualLookup("bruising", in: app)
        XCTAssertTrue(text(in: popup, containing: "Relentless and exhausting in effect.").waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "Discoloration left by an impact.").exists)
        XCTAssertFalse(text(in: popup, containing: "To injure tissue by impact.").exists)
        app.buttons["page-tools.done"].tap()

        showSettingsHome(in: app)
        chooseProfileOption(in: app, picker: "profile.inflection-language", option: "English")
        XCTAssertTrue(app.staticTexts["English inflected lookup is ready."].waitForExistence(timeout: 8))
        app.tabBars.buttons["Browser"].tap()
        submitManualLookup("lawmakers", in: app)
        XCTAssertTrue(text(in: popup, containing: "A person who helps make laws.").waitForExistence(timeout: 5))
        app.buttons["page-tools.done"].tap()
        submitManualLookup("bruising", in: app)
        let derived = text(in: popup, containing: "To injure tissue by impact.")
        for _ in 0..<3 {
            if derived.exists { break }
            popup.swipeUp()
        }
        XCTAssertTrue(derived.waitForExistence(timeout: 5))
        app.buttons["page-tools.done"].tap()
        submitManualLookup("unsampledword", in: app)
        XCTAssertTrue(popup.staticTexts["No definition found."].waitForExistence(timeout: 5))
        XCTAssertFalse(popup.staticTexts[installed].exists)
        app.buttons["page-tools.done"].tap()

        switchBrowserMode(in: app)
        let web = app.webViews.firstMatch
        let bruising = web.staticTexts["bruising"]
        revealTranslationContent(bruising, scrollingDown: true, in: web)
        XCTAssertTrue(bruising.isHittable)
        bruising.tap()
        XCTAssertTrue(text(in: popup, containing: "Relentless and exhausting in effect.").waitForExistence(timeout: 5))
        XCTAssertFalse(text(in: popup, containing: "To injure tissue by impact.").exists)
        attach("reading-inflection-compact")
        popup.buttons["lookup.expand"].tap()
        let details = app.navigationBars["Dictionary lookup"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        for gloss in ["Relentless and exhausting in effect.", "Discoloration left by an impact.",
                      "To injure tissue by impact."] {
            let visible = text(in: popup, containing: gloss)
            for _ in 0..<3 {
                if visible.exists { break }
                popup.swipeUp()
            }
            XCTAssertTrue(visible.exists)
        }
        XCTAssertFalse(text(in: popup, containing: "A noun-only mark from impact.").exists)
        attach("reading-inflection-expanded")
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        popup.buttons["lookup.close"].tap()

        let lawmakers = web.staticTexts["lawmakers"]
        revealTranslationContent(lawmakers, scrollingDown: true, in: web)
        XCTAssertTrue(lawmakers.isHittable)
        lawmakers.tap()
        XCTAssertTrue(popup.staticTexts["lawmaker"].waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "A legislator in a second synthetic entry.").exists)

        app.terminate()
        let japanese = startApp(language: "en", servePacks: false, appLanguage: "ja")
        japanese.tabBars.buttons["設定"].tap()
        let japaneseStatus = japanese.staticTexts["英語の活用形検索を利用できます。"]
        revealSettingsRow(japaneseStatus, scrollingDown: true, in: japanese)
        XCTAssertTrue(japaneseStatus.isHittable)
        attach("settings-inflection-readiness-japanese")
    }

    @MainActor
    private func submitManualLookup(_ word: String, in app: XCUIApplication) {
        app.buttons["browser.page-tools"].tap()
        app.buttons["Look Up Word"].tap()
        let field = app.textFields["browser.lookup-input"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(word + "\n")
    }

    @MainActor
    private func installPack(in app: XCUIApplication, code: String, language: String,
                             capture: Bool = false, activate: Bool = true) {
        openSettings(.languagePacks, in: app)
        let status = app.staticTexts["pack.status.\(code)"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Not installed")
        app.buttons["pack.download.\(code)"].tap()
        let installed = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                             "pack.status.\(code)", "Available offline")).firstMatch
        XCTAssertTrue(installed.waitForExistence(timeout: 10))
        if capture { attach("language-pack-management") }
        showSettingsHome(in: app)
        guard activate else { return }
        if capture {
            XCTAssertTrue(profilePicker(in: app, id: "profile.inflection-language", value: "Exact matches only")
                .waitForExistence(timeout: 5))
        }
        chooseProfileOption(in: app, picker: "profile.inflection-language", option: language)
        XCTAssertTrue(profilePicker(in: app, id: "profile.inflection-language", value: language).waitForExistence(timeout: 5))
    }

    @MainActor
    func testFirstReadingLookupImportsDictionaryFromFiles() {
        let app = startApp(translation: true, dictionaryPicker: true)
        openSettings(.installedDictionaries, in: app)
        let export = app.buttons["Save fixture ZIP to Files"]
        guard export.waitForExistence(timeout: 5) else {
            XCTFail("The dictionary ZIP fixture was unavailable for export.")
            return
        }
        export.tap()
        let save = app.buttons["Save"].firstMatch
        guard save.waitForExistence(timeout: 25) else {
            XCTFail("The Files export picker did not open.")
            return
        }
        if !save.isEnabled {
            let local = app.staticTexts["On My iPhone"].firstMatch
            if local.exists && local.isHittable { local.tap() }
        }
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10))

        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        let page = app.webViews.firstMatch
        let cedar = page.links["cedar"]
        XCTAssertTrue(cedar.waitForExistence(timeout: 5))
        let initialY = cedar.frame.midY
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)),
                    withVelocity: .slow, thenHoldForDuration: 0.25)
        let scrolledY = cedar.frame.midY
        XCTAssertLessThan(scrolledY, initialY - 20)

        cedar.tap()
        let popup = lookupCard(in: app)
        let importer = popup.buttons["Import Dictionary…"]
        XCTAssertTrue(importer.waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["No dictionaries installed."].exists)
        attach("reading-first-use-dictionary-import")

        let cancel = app.buttons["Cancel"].firstMatch
        importer.tap()
        guard cancel.waitForExistence(timeout: 25) else {
            XCTFail("The Reading Mode action did not open the dictionary Files picker.")
            return
        }
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(importer.isHittable)
        XCTAssertFalse(app.alerts["Local library"].exists)
        XCTAssertTrue(app.tabBars.buttons["Browser"].isSelected)
        XCTAssertEqual(app.buttons["browser.page-tools"].value as? String, "Reading Mode")
        XCTAssertEqual(cedar.frame.midY, scrolledY, accuracy: 3)

        importer.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 25))
        let filename = "FirstDictionary-\(libraryID.prefix(8))"
        let zip = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@ OR identifier BEGINSWITH %@", filename, filename
        )).firstMatch
        let browse = app.buttons["Browse"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 5))
        if !browse.isSelected { browse.tap() }
        if !zip.waitForExistence(timeout: 3) {
            let local = app.staticTexts["On My iPhone"].firstMatch
            XCTAssertTrue(local.waitForExistence(timeout: 5))
            local.tap()
        }
        guard zip.waitForExistence(timeout: 10), zip.isHittable else {
            XCTFail("The exported dictionary ZIP was not selectable in Files.")
            return
        }
        zip.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(popup.waitForNonExistence(timeout: 15))
        XCTAssertFalse(app.alerts["Local library"].exists)
        XCTAssertTrue(app.tabBars.buttons["Browser"].isSelected)
        XCTAssertEqual(app.buttons["browser.page-tools"].value as? String, "Reading Mode")
        XCTAssertEqual(cedar.frame.midY, scrolledY, accuracy: 3)

        cedar.tap()
        XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        XCTAssertFalse(page.staticTexts["Linked destination"].exists)
        attach("reading-definition-after-dictionary-import")
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let unmatched = page.staticTexts["Boats will find safe shelter from the wind here."]
        XCTAssertTrue(unmatched.isHittable)
        unmatched.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.25)).tap()
        XCTAssertTrue(popup.staticTexts["No definition found."].waitForExistence(timeout: 5))
        XCTAssertFalse(popup.buttons["Import Dictionary…"].exists)
        XCTAssertFalse(popup.buttons["Dictionary Assignments"].exists)
    }

    @MainActor
    func testReadingLookupOpensCurrentProfileDictionaryAssignments() {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        let title = "Browlingo Test Dictionary"
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        createProfile("Reading Study", in: app)
        app.tabBars.buttons["Browser"].tap()
        // New profiles start with their own blank tab.
        enterFixtureAddress("TestDestination.html", in: app)
        let word = app.webViews.staticTexts["Linked destination"]
        XCTAssertTrue(word.waitForExistence(timeout: 8))
        switchBrowserMode(in: app)
        let wordTap = word.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        wordTap.tap()

        let popup = lookupCard(in: app)
        let assignments = popup.buttons["Dictionary Assignments"]
        XCTAssertTrue(assignments.waitForExistence(timeout: 5))
        XCTAssertFalse(popup.buttons["Import Dictionary…"].exists)
        assignments.tap()
        let assignmentBar = app.navigationBars["Dictionary Assignments"]
        XCTAssertTrue(assignmentBar.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Dictionaries for Reading Study"].exists)
        let toggle = app.switches["dictionary.use.\(title)"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        assignmentBar.buttons["Done"].tap()
        XCTAssertTrue(assignmentBar.waitForNonExistence(timeout: 5))
        XCTAssertTrue(assignments.isHittable)
        XCTAssertEqual(app.buttons["browser.page-tools"].value as? String, "Reading Mode")

        let tools = app.buttons["browser.page-tools"]
        tools.tap()
        app.buttons["Tabs"].tap()
        let newTab = app.buttons["browser.new-tab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 5))
        newTab.tap()
        XCTAssertTrue(app.staticTexts["Open a website"].waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)
        tools.tap()
        app.buttons["Tabs"].tap()
        let priorTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Linked destination,")).firstMatch
        XCTAssertTrue(priorTab.waitForExistence(timeout: 5))
        priorTab.tap()
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)

        wordTap.tap()
        XCTAssertTrue(assignments.waitForExistence(timeout: 5))
        showSettingsHome(in: app)
        let profile = profilePicker(in: app, id: "profile.active", value: "Reading Study")
        tapProfileValue(profile)
        app.buttons["Default"].tap()
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: "Default").waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].waitForExistence(timeout: 8))
        XCTAssertFalse(popup.exists)

        showSettingsHome(in: app)
        tapProfileValue(profilePicker(in: app, id: "profile.active", value: "Default"))
        app.buttons["Reading Study"].tap()
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(word.waitForExistence(timeout: 8))
        XCTAssertFalse(popup.exists)
    }

    @MainActor
    func testReadingLookupSaveAndPersistence() {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        attach("dictionaries-after-import")

        app.tabBars.buttons["Learning"].tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        createLanguageDeck("English", tag: "en", in: app, capture: true)
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "English").waitForExistence(timeout: 5))
        app.buttons["learning.deck.General"].tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()

        let tools = app.buttons["browser.page-tools"]
        XCTAssertEqual(tools.value as? String, "Browsing Mode")
        switchBrowserMode(in: app)
        XCTAssertEqual(tools.value as? String, "Reading Mode")

        let link = app.webViews.links["Find cedar here"]
        let popup = lookupCard(in: app)
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)
        attach("browser-reading-page")
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        let definition = text(in: popup, containing: "A conifer with aromatic timber.")
        XCTAssertTrue(definition.waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["cedar"].exists)
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Linked destination"].exists)
        attach("reading-dictionary-popup")

        let saveDeck = popup.buttons["lookup.save-deck"]
        XCTAssertTrue(saveDeck.waitForExistence(timeout: 5))
        saveDeck.tap()
        let english = app.buttons["English · English"].firstMatch
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        english.tap()
        let selectedDestination = popup.buttons.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "lookup.save-deck", "English"
        )).firstMatch
        XCTAssertTrue(selectedDestination.waitForExistence(timeout: 5))
        tapSaveWord(popup, language: "en", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let word = app.webViews.staticTexts["harbor"]
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        word.tap()
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "A protected stretch of water where vessels can moor.").waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["harbor"].exists)
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).doubleTap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)
        attach("reading-link-destination")

        app.terminate()
        let relaunched = startApp()
        relaunched.tabBars.buttons["Learning"].tap()
        let englishDeck = learningText(in: relaunched, id: "learning.selected-deck", label: "English")
        XCTAssertTrue(englishDeck.waitForExistence(timeout: 5))
        XCTAssertTrue(learningText(in: relaunched, id: "learning.due", label: "1 due").waitForExistence(timeout: 5))
        attach("learning-after-relaunch")

        relaunched.buttons["learning.start-review"].tap()
        guard learningText(in: relaunched, id: "review.term", label: "cedar").waitForExistence(timeout: 5) else {
            XCTFail("Review now did not open the saved cedar card.")
            return
        }
        XCTAssertFalse(relaunched.staticTexts["review.answer"].exists)
        XCTAssertFalse(relaunched.buttons["review.rating.good"].exists)
        XCTAssertFalse(relaunched.staticTexts["review.excerpt"].exists)
        XCTAssertFalse(relaunched.staticTexts["review.source-label"].exists)
        attach("learning-review-front")
        relaunched.buttons["review.show-answer"].tap()
        let answer = relaunched.staticTexts["review.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        XCTAssertTrue(answer.label.contains("A conifer with aromatic timber."))
        let excerpt = relaunched.staticTexts["review.excerpt"]
        XCTAssertTrue(excerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(excerpt.label, "Find cedar here")
        XCTAssertEqual(relaunched.staticTexts["review.source-label"].label, "Reading fixture")
        attach("learning-review-back")

        relaunched.buttons["review.rating.good"].tap()
        XCTAssertTrue(relaunched.staticTexts["review.next-date"].waitForExistence(timeout: 5))
        let done = relaunched.buttons["review.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(learningText(in: relaunched, id: "learning.due", label: "0 due").waitForExistence(timeout: 5))
        XCTAssertEqual(relaunched.buttons["learning.deck.English"].value as? String, "English, 1 card, 0 due")
        attach("learning-decks")

        relaunched.terminate()
        let persisted = startApp()
        persisted.tabBars.buttons["Learning"].tap()
        XCTAssertTrue(learningText(in: persisted, id: "learning.selected-deck", label: "English").waitForExistence(timeout: 5))
        XCTAssertTrue(learningText(in: persisted, id: "learning.due", label: "0 due").waitForExistence(timeout: 5))
        XCTAssertTrue(persisted.staticTexts["review.next-date"].exists)
        openSettings(.installedDictionaries, in: persisted)
        XCTAssertTrue(persisted.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 5))

        // Save the same entry in a different deck from a private tab.
        persisted.tabBars.buttons["Learning"].tap()
        persisted.buttons["learning.deck.General"].tap()
        XCTAssertTrue(learningText(in: persisted, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        persisted.tabBars.buttons["Browser"].tap()
        persisted.buttons["browser.page-tools"].tap()
        persisted.buttons["Tabs"].tap()
        persisted.buttons["browser.new-private-tab"].tap()
        enterFixtureAddress("TestPage.html", in: persisted)
        let privateLink = persisted.webViews.links["Find cedar here"]
        XCTAssertTrue(privateLink.waitForExistence(timeout: 8))
        switchBrowserMode(in: persisted)
        privateLink.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        let privateLookup = lookupCard(in: persisted)
        XCTAssertTrue(text(in: privateLookup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        tapSaveWord(privateLookup, language: "en", in: persisted)
        XCTAssertTrue(privateLookup.buttons["Saved"].waitForExistence(timeout: 5))
        privateLookup.buttons["Close definition"].tap()
        persisted.tabBars.buttons["Learning"].tap()
        persisted.buttons["learning.start-review"].tap()
        XCTAssertTrue(learningText(in: persisted, id: "review.term", label: "cedar").waitForExistence(timeout: 5))
        persisted.buttons["review.show-answer"].tap()
        XCTAssertTrue(persisted.staticTexts["review.answer"].waitForExistence(timeout: 5))
        XCTAssertFalse(persisted.staticTexts["review.excerpt"].exists)
        XCTAssertFalse(persisted.staticTexts["review.source-label"].exists)
    }

    @MainActor
    func testBrowsingFollowsLinkOnSingleTap() {
        let app = startApp()
        let link = app.webViews.links["Find cedar here"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["browser.page-tools"].value as? String, "Browsing Mode")
        link.tap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        XCTAssertFalse(lookupCard(in: app).exists)
        attach("browsing-link-destination")
    }

    @MainActor
    func testReadingModeShowsAndRestoresInlineTranslationsUsingFixtureEngine() {
        let app = startApp(translation: true)
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        let title = "Browlingo Test Dictionary"
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        openSettings(.assignments, in: app)
        chooseProfileOption(in: app, picker: "dictionary.definition-language.\(title)", option: "Japanese")

        openTranslationSettings(in: app)
        chooseProfileOption(in: app, picker: "translation.selection-display", option: "Translation Only")
        XCTAssertTrue(profilePicker(in: app, id: "translation.page-display", value: "Original and Translation").exists)
        XCTAssertTrue(profilePicker(in: app, id: "translation.selection-display", value: "Translation Only").exists)
        attach("settings-translation")

        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        let harbor = app.webViews.staticTexts["harbor"]
        let status = app.staticTexts["translation.status"]
        XCTAssertTrue(harbor.waitForExistence(timeout: 5))
        app.webViews.buttons["Select harbor in fixture"].tap()
        requestFixtureTranslation("Translate Selection", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertEqual(status.label, "Translated one text section on this device.")
        XCTAssertTrue(harbor.waitForNonExistence(timeout: 5))
        attach("browser-selection-translation")

        translationMenuAction("Restore Original", in: app)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertTrue(harbor.waitForExistence(timeout: 5))

        let web = app.webViews.firstMatch
        let pageHeading = web.staticTexts["Translation fixture"]
        XCTAssertTrue(pageHeading.isHittable)
        let scrollStart = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        let scrollEnd = scrollStart.withOffset(CGVector(dx: 0, dy: -144))
        scrollStart.press(forDuration: 0.06, thenDragTo: scrollEnd,
                          withVelocity: .slow, thenHoldForDuration: 0.25)
        XCTAssertFalse(pageHeading.isHittable)
        XCTAssertTrue(web.staticTexts["Boats will find safe shelter from the wind here."].isHittable)
        attach("browser-scroll-edges")
        web.swipeDown()
        revealTranslationContent(harbor, scrollingDown: false, in: web)
        XCTAssertTrue(harbor.isHittable)

        requestFixtureTranslation("Translate Page", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertTrue(harbor.exists)
        let paragraph = web.staticTexts["[Fixture ja] The cedar grows beside the harbor, where boats rest."]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        attach("browser-page-translation")

        let table = web.staticTexts["[Fixture ja] The tide is low."]
        revealTranslationContent(table, scrollingDown: true, in: web)
        XCTAssertTrue(table.isHittable)
        attach("browser-page-translation-structure")

        let reply = web.staticTexts["[Fixture ja] The lower trail is still dry."]
        revealTranslationContent(reply, scrollingDown: true, in: web)
        XCTAssertTrue(reply.isHittable)
        XCTAssertTrue(web.staticTexts["[Fixture ja] The tide chart makes a big difference today."].exists)
        attach("browser-page-translation-discussion")

        let link = web.links["cedar"]
        revealTranslationContent(link, scrollingDown: false, in: web)
        XCTAssertTrue(link.isHittable)
        link.tap()
        let lookup = lookupCard(in: app)
        XCTAssertTrue(text(in: lookup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        XCTAssertTrue(app.webViews.staticTexts["Translation fixture"].exists)
        link.doubleTap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 10))
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertTrue(lookup.waitForNonExistence(timeout: 5))

        openTranslationSettings(in: app)
        chooseProfileOption(in: app, picker: "translation.automatic.other", option: "Japanese")
        XCTAssertTrue(profilePicker(in: app, id: "translation.automatic.other", value: "Japanese").waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].exists)
    }

    @MainActor
    func testReadingTranslationOnLiveFixtureThread() {
        let app = startApp(translation: true)
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        let title = "Browlingo Test Dictionary"
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        openSettings(.assignments, in: app)
        chooseProfileOption(in: app, picker: "dictionary.definition-language.\(title)", option: "Japanese")
        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        let web = app.webViews.firstMatch
        let status = app.staticTexts["translation.status"]
        requestFixtureTranslation("Translate Page", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertTrue(status.label.hasPrefix("Translated "))
        let oldPost = web.staticTexts["[Fixture ja] The tide chart makes a big difference today."]
        let unchangedReply = web.staticTexts["[Fixture ja] The lower trail is still dry."]
        XCTAssertTrue(oldPost.exists && unchangedReply.exists)
        requestFixtureTranslation("Translate Page", in: app)
        let restoreNotice = app.staticTexts["translation.message"]
        XCTAssertTrue(restoreNotice.waitForExistence(timeout: 8))
        XCTAssertEqual(restoreNotice.label, "Restore the original before starting another translation.")
        let update = web.buttons["Update fixture thread"]
        revealTranslationContent(update, scrollingDown: true, in: web)
        XCTAssertTrue(update.isHittable)
        update.tap()
        XCTAssertTrue(oldPost.waitForNonExistence(timeout: 5))
        XCTAssertTrue(unchangedReply.exists)
        XCTAssertTrue(web.staticTexts["The cedar bridge is open again."].exists)
        let newReply = web.staticTexts["[Fixture ja] The cedar bridge is open again."]
        XCTAssertFalse(newReply.exists)
        let stale = app.staticTexts.matching(identifier: "translation.status")
            .matching(NSPredicate(format: "label == %@", "Page changed. Refresh translation.")).firstMatch
        XCTAssertTrue(stale.waitForExistence(timeout: 5))
        XCTAssertFalse(restoreNotice.exists)
        attach("browser-live-translation-stale")
        let position = update.frame.minY - web.frame.minY
        translationMenuAction("Refresh Translation", in: app)
        let editedPost = web.staticTexts["[Fixture ja] The tide chart makes a big difference after tonight's rain."]
        XCTAssertTrue(editedPost.waitForExistence(timeout: 8))
        XCTAssertTrue(newReply.exists)
        XCTAssertTrue(unchangedReply.exists)
        XCTAssertFalse(oldPost.exists)
        XCTAssertTrue(stale.waitForNonExistence(timeout: 5))
        XCTAssertEqual(update.frame.minY - web.frame.minY, position, accuracy: 4)
        revealTranslationContent(newReply, scrollingDown: true, in: web)
        XCTAssertTrue(newReply.isHittable)
        attach("browser-live-translation-refreshed")

        let link = web.links["cedar"]
        revealTranslationContent(link, scrollingDown: false, in: web)
        XCTAssertTrue(link.isHittable)
        link.tap()
        let lookup = lookupCard(in: app)
        XCTAssertTrue(text(in: lookup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        link.doubleTap()
        XCTAssertTrue(web.staticTexts["Linked destination"].waitForExistence(timeout: 10))
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func revealTranslationContent(_ element: XCUIElement, scrollingDown: Bool, in web: XCUIElement) {
        for _ in 0..<6 {
            if element.exists, element.isHittable { return }
            let start = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollingDown ? 0.75 : 0.3))
            let finish = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollingDown ? 0.3 : 0.75))
            start.press(forDuration: 0.05, thenDragTo: finish)
        }
    }

    @MainActor
    private func openTranslationSettings(in app: XCUIApplication) {
        app.tabBars.buttons["Settings"].tap()
        if app.navigationBars["Translation"].exists { return }
        showSettingsHome(in: app)
        let link = app.buttons["settings.translation"]
        revealSettingsRow(link, scrollingDown: true, in: app)
        link.tap()
        XCTAssertTrue(app.navigationBars["Translation"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func translationMenuAction(_ label: String, in app: XCUIApplication) {
        app.buttons["browser.page-tools"].tap()
        let translations = app.buttons["Translation"]
        XCTAssertTrue(translations.waitForExistence(timeout: 5))
        XCTAssertTrue(translations.isHittable)
        translations.tap()
        let action = app.buttons[label]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        XCTAssertTrue(action.isHittable && action.isEnabled)
        action.tap()
    }

    @MainActor
    private func requestFixtureTranslation(_ scope: String, in app: XCUIApplication) {
        translationMenuAction(scope, in: app)
        let target = app.buttons["translation.target.ja"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.tap()
    }

    @MainActor
    func testPageAnalysisPrivateHighlightsAndReadingList() {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        let link = app.webViews.links["Find cedar here"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 5))
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].exists)
        tapSaveWord(popup, language: "en", in: app, captureLanguage: true)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let tools = app.buttons["browser.page-tools"]
        tools.tap()
        app.buttons["Turn Word Highlights On"].tap()
        let marks = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "highlights.status", "1 highlight visible"
        )).firstMatch
        XCTAssertTrue(marks.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Saved, not reviewed"].exists)
        attach("reading-vocabulary-highlights")

        tools.tap()
        app.buttons["Page Analysis"].tap()
        let coverage = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "analysis.coverage", "0%"
        )).firstMatch
        XCTAssertTrue(coverage.waitForExistence(timeout: 5))
        let difficulty = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "analysis.difficulty", "Hard"
        )).firstMatch
        XCTAssertTrue(difficulty.exists)
        XCTAssertTrue(app.staticTexts["Not tracked"].exists)
        attach("reading-page-analysis")
        app.buttons["page-tools.done"].tap()
        XCTAssertTrue(marks.waitForExistence(timeout: 8))

        tools.tap()
        let save = app.buttons["Add to Reading List"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        // Reopen the menu until its saved state reflects the asynchronous coverage snapshot.
        let savedState = app.buttons["Page saved"]
        let deadline = Date().addingTimeInterval(8)
        repeat {
            tools.tap()
            if savedState.waitForExistence(timeout: 1) { break }
            dismissBrowserMenu(in: app)
        } while Date() < deadline
        XCTAssertTrue(savedState.exists)
        if savedState.exists {
            XCTAssertFalse(savedState.isEnabled)
            dismissBrowserMenu(in: app)
        }
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).doubleTap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)

        tools.tap()
        app.buttons["Reading List"].tap()
        let saved = app.buttons["reading-list.open"].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(saved.label, "Reading fixture")
        XCTAssertTrue((saved.value as? String)?.contains("Known coverage at save 0%") == true)
        attach("reading-list-saved-pages")
        saved.tap()
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Reading List"].exists)

        app.terminate()
        let relaunched = startApp()
        relaunched.buttons["browser.page-tools"].tap()
        relaunched.buttons["Reading List"].tap()
        XCTAssertTrue(relaunched.buttons["reading-list.open"].firstMatch.waitForExistence(timeout: 5))
        relaunched.buttons["reading-list.remove"].firstMatch.tap()
        XCTAssertTrue(relaunched.staticTexts["No saved pages"].waitForExistence(timeout: 5))
        XCTAssertFalse(relaunched.buttons["reading-list.open"].exists)
    }

    @MainActor
    private func tapProfileValue(_ switcher: XCUIElement) {
        // XCTest can report the whole row even though only the trailing value opens the menu.
        switcher.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.5)).tap()
    }

    @MainActor
    func testProfilesPersistSearchSettingsAndDictionaryUse() {
        let app = startApp(language: "ja")
        showSettingsHome(in: app)
        assertDictionaryFilePicker(in: app)
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        let title = "Browlingo Japanese Fixture"
        let toggleID = "dictionary.use.\(title)"
        let languageID = "dictionary.language.\(title)"
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches[toggleID].exists)
        openSettings(.assignments, in: app)
        let dictionary = app.switches[toggleID]
        XCTAssertTrue(dictionary.waitForExistence(timeout: 5))
        XCTAssertEqual(dictionary.value as? String, "1")

        showSettingsHome(in: app)
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: "Default").waitForExistence(timeout: 5))
        createProfile("Island Study", in: app)
        let switcher = profilePicker(in: app, id: "profile.active", value: "Island Study")
        let switcherFrame = switcher.frame
        attach("settings-profile-switch-closed")

        let labelPosition = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: app.frame.width * 0.16, dy: switcherFrame.midY - app.frame.minY
        ))
        labelPosition.tap()
        let defaultChoice = app.buttons["Default"]
        XCTAssertFalse(defaultChoice.exists)
        tapProfileValue(switcher)
        let currentChoice = app.buttons["Island Study"]
        XCTAssertTrue(currentChoice.waitForExistence(timeout: 5))
        XCTAssertTrue(defaultChoice.isHittable)
        XCTAssertGreaterThan(currentChoice.frame.union(defaultChoice.frame).midX, app.frame.midX)
        let managementInMenu = app.buttons.matching(NSPredicate(
            format: "label == %@ AND identifier != %@", "Manage Profiles", "settings.profiles"
        )).firstMatch
        XCTAssertFalse(managementInMenu.exists)
        attach("settings-profile-menu")
        labelPosition.tap()
        XCTAssertTrue(defaultChoice.waitForNonExistence(timeout: 5))
        XCTAssertTrue(switcher.isHittable)
        tapProfileValue(switcher)
        XCTAssertTrue(defaultChoice.waitForExistence(timeout: 5))
        defaultChoice.tap()
        let defaultSwitcher = profilePicker(in: app, id: "profile.active", value: "Default")
        XCTAssertTrue(defaultSwitcher.waitForExistence(timeout: 5))
        tapProfileValue(defaultSwitcher)
        XCTAssertTrue(currentChoice.waitForExistence(timeout: 5))
        currentChoice.tap()
        XCTAssertTrue(switcher.waitForExistence(timeout: 5))

        verifyLanguageSearchSettings(in: app)
        installPack(in: app, code: "ja", language: "Japanese")
        let inflected = profilePicker(in: app, id: "profile.inflection-language", value: "Japanese")
        inflected.tap()
        XCTAssertTrue(app.buttons["Exact matches only"].waitForExistence(timeout: 5))
        attach("settings-inflected-lookup-menu")
        app.buttons["Japanese"].tap()
        chooseProfileOption(in: app, picker: "profile.results-language", option: "English")
        XCTAssertTrue(profilePicker(in: app, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        chooseProfileOption(in: app, picker: "profile.search-engine", option: "Naver")
        XCTAssertTrue(profilePicker(in: app, id: "profile.search-engine", value: "Naver").waitForExistence(timeout: 5))
        assertProviderDefaultLanguage(in: app)
        chooseProfileOption(in: app, picker: "profile.search-engine", option: "Google")
        XCTAssertTrue(profilePicker(in: app, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        chooseProfileOption(in: app, picker: "profile.word-index", option: "Japanese 五十音")
        XCTAssertTrue(profilePicker(in: app, id: "profile.word-index", value: "Japanese 五十音").waitForExistence(timeout: 5))
        attach("profiles-search-settings")

        openSettings(.installedDictionaries, in: app)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches[toggleID].exists)
        openSettings(.assignments, in: app)
        XCTAssertTrue(dictionary.waitForExistence(timeout: 5))
        XCTAssertEqual(dictionary.value as? String, "0")
        XCTAssertTrue(profilePicker(in: app, id: languageID, value: "Unspecified").exists)
        chooseProfileOption(in: app, picker: languageID, option: "Japanese")
        XCTAssertTrue(profilePicker(in: app, id: languageID, value: "Japanese").waitForExistence(timeout: 5))
        dictionary.tap()
        let enabledDictionary = app.switches.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", toggleID, "1"
        )).firstMatch
        XCTAssertTrue(enabledDictionary.waitForExistence(timeout: 5))
        let definition = "dictionary.definition-language.\(title)"
        chooseProfileOption(in: app, picker: definition, option: "English")
        XCTAssertTrue(profilePicker(in: app, id: definition, value: "English").waitForExistence(timeout: 5))
        attach("profile-dictionary-settings")

        showSettingsHome(in: app)
        let derivedLanguages = app.buttons["profile.study-languages"]
        revealSettingsRow(derivedLanguages, scrollingDown: true, in: app)
        derivedLanguages.tap()
        let japanese = app.descendants(matching: .any).matching(identifier: "profile.study-language.ja").firstMatch
        XCTAssertTrue(japanese.waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "profile.study-language.en").firstMatch.exists)
        attach("settings-study-languages")

        openProfileManagement(in: app)
        let rename = app.buttons["Rename Island Study"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.tap()
        let form = app.alerts["Rename profile"]
        let name = form.textFields["Profile name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "Island Study")
        name.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        name.typeText(" JP")
        form.buttons["Save"].tap()
        let renamed = app.buttons["Rename Island Study JP"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))
        attach("settings-profile-management")
        showSettingsHome(in: app)
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: "Island Study JP").waitForExistence(timeout: 5))

        app.tabBars.buttons["Learning"].tap()
        let otherGroup = app.descendants(matching: .any).matching(identifier: "learning.deck-group.other").firstMatch
        let general = app.buttons["learning.deck.General"]
        let related = app.switches["learning.related-decks"]
        XCTAssertTrue(otherGroup.waitForExistence(timeout: 5))
        XCTAssertTrue(general.exists)
        related.tap()
        XCTAssertTrue(general.waitForNonExistence(timeout: 5))
        related.tap()
        XCTAssertTrue(general.waitForExistence(timeout: 5))
        attach("learning-shared-decks")
        general.tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        let manageDeck = app.buttons["learning.manage-deck"]
        XCTAssertTrue(manageDeck.waitForExistence(timeout: 5))
        if !manageDeck.isHittable { app.swipeDown() }
        XCTAssertTrue(manageDeck.isHittable)
        manageDeck.tap()
        XCTAssertTrue(app.navigationBars["Manage Deck"].waitForExistence(timeout: 5))
        let link = deckLinkAction("Link to This Profile", in: app)
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertTrue(link.isHittable)
        link.tap()
        let unlink = deckLinkAction("Unlink from This Profile", in: app)
        XCTAssertTrue(unlink.waitForExistence(timeout: 5))
        unlink.tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(unlink.waitForExistence(timeout: 5))
        app.navigationBars["Manage Deck"].buttons["Done"].tap()
        let words = app.buttons["learning.words"]
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        words.tap()
        let indexLanguage = app.buttons["learning.index-language"]
        XCTAssertTrue(indexLanguage.waitForExistence(timeout: 5))
        XCTAssertEqual(indexLanguage.value as? String, "Japanese 五十音")

        app.terminate()
        let relaunched = startApp(language: "ja", servePacks: false)
        showSettingsHome(in: relaunched)
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.active", value: "Island Study JP").waitForExistence(timeout: 5))
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "English").exists)
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.inflection-language", value: "Japanese").exists)
        revealSettingsRow(relaunched.buttons["profile.word-index"], scrollingDown: true, in: relaunched)
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.word-index", value: "Japanese 五十音").exists)

        chooseProfileOption(in: relaunched, picker: "profile.active", option: "Default")
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "Automatic").waitForExistence(timeout: 5))
        openLanguageSearch(in: relaunched)
        let shared = searchOption("naver", value: "Off", in: relaunched)
        XCTAssertTrue(shared.waitForExistence(timeout: 5))
        showSettingsHome(in: relaunched)
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.inflection-language", value: "Exact matches only").exists)
        revealSettingsRow(relaunched.buttons["profile.word-index"], scrollingDown: true, in: relaunched)
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.word-index", value: "English A–Z").exists)
        openSettings(.assignments, in: relaunched)
        XCTAssertTrue(profilePicker(in: relaunched, id: languageID, value: "Unspecified").waitForExistence(timeout: 5))
        XCTAssertEqual(relaunched.switches[toggleID].value as? String, "1")

        showSettingsHome(in: relaunched)
        chooseProfileOption(in: relaunched, picker: "profile.active", option: "Island Study JP")
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        openSettings(.assignments, in: relaunched)
        let restored = relaunched.switches[toggleID]
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertEqual(restored.value as? String, "1")
        XCTAssertTrue(profilePicker(in: relaunched, id: languageID, value: "Japanese").exists)
        XCTAssertTrue(profilePicker(in: relaunched, id: definition, value: "English").exists)
    }

    @MainActor
    func testPDFReaderLooksUpSelectableTextAndRecognizesImagePage() throws {
        let app = startMediaReader("readers.pdf")
        showSettingsHome(in: app)
        chooseProfileOption(in: app, picker: "settings.reader-direction", option: "Right to left")
        defer {
            showSettingsHome(in: app)
            chooseProfileOption(in: app, picker: "settings.reader-direction", option: "Left to right")
        }
        app.tabBars.buttons["Library"].tap()
        app.buttons["pdf.test-open"].tap()
        XCTAssertTrue(app.staticTexts["pdf.page"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["pdf.page"].label, "Page 1 of 2")
        XCTAssertEqual(app.staticTexts["pdf.text-source"].label, "PDF text")
        XCTAssertLessThan(app.buttons["Next page"].frame.midX, app.buttons["Previous page"].frame.midX)

        let canvas = app.descendants(matching: .any).matching(identifier: "pdf.canvas").firstMatch
        guard canvas.waitForExistence(timeout: 5) else {
            XCTFail("The PDF page surface is unavailable")
            return
        }
        canvas.swipeRight()
        assertPDFPage(2, in: app)
        canvas.swipeLeft()
        assertPDFPage(1, in: app)

        let readingDirection = app.buttons["reader.direction"]
        XCTAssertTrue(readingDirection.waitForExistence(timeout: 5))
        readingDirection.tap()
        app.buttons["Left to right"].tap()
        XCTAssertLessThan(app.buttons["Previous page"].frame.midX, app.buttons["Next page"].frame.midX)
        attach("reader-pdf-direction")

        let linkedWord = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        linkedWord.tap()
        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").waitForExistence(timeout: 8))
        assertPDFPage(1, in: app)
        assertLookupNearPDFWord(popup, canvas: canvas)
        attach("reader-pdf-word-hit")
        popup.buttons["lookup.expand"].tap()
        let details = app.navigationBars["Dictionary lookup"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "A conifer with aromatic timber.").exists)
        popup.buttons["lookup.close"].tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        tapSaveWord(popup, language: "en", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        dismissMediaLookup(in: app, definition: "A conifer with aromatic timber.")
        app.buttons["pdf.page-text"].tap()
        assertSavedReaderWord(app.buttons["cedar"].firstMatch)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 5))
        attach("reader-pdf-text")

        linkedWord.doubleTap()
        assertPDFPage(2, in: app)
        XCTAssertFalse(popup.exists)
        let recognize = app.buttons["pdf.recognize"]
        XCTAssertTrue(recognize.waitForExistence(timeout: 5))
        recognize.tap()
        let source = app.staticTexts["pdf.text-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 35))
        XCTAssertEqual(source.label, "Recognized on this device")
        app.buttons["Previous page"].tap()
        assertPDFPage(1, in: app)
        XCTAssertEqual(source.label, "PDF text")
        app.buttons["Next page"].tap()
        assertPDFPage(2, in: app)
        XCTAssertEqual(source.label, "Recognized on this device",
                       "Returning to the last scanned page should keep its completed OCR.")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(text(in: popup, containing: "A protected stretch of water where vessels can moor.").waitForExistence(timeout: 8))
        assertLookupNearPDFWord(popup, canvas: canvas)
        tapSaveWord(popup, language: "en", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        dismissMediaLookup(in: app, definition: "A protected stretch of water where vessels can moor.")

        app.buttons["pdf.page-text"].tap()
        let accessibleWord = app.buttons["harbor"]
        assertSavedReaderWord(accessibleWord)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 5))
        attach("reader-pdf-ocr")

        app.buttons["pdf.page-text"].tap()
        XCTAssertTrue(accessibleWord.waitForExistence(timeout: 5))
        accessibleWord.tap()
        XCTAssertTrue(text(in: popup, containing: "A protected stretch of water where vessels can moor.").waitForExistence(timeout: 8))

        let definition = "A protected stretch of water where vessels can moor."
        dismissMediaLookup(in: app, definition: definition)
        let fitted = try pdfCanvasSample(canvas)
        canvas.pinch(withScale: 2.0, velocity: 1.0)
        let reading = try pdfCanvasSample(canvas)
        let fitDifference = pdfCanvasDifference(fitted, reading)
        XCTAssertGreaterThan(fitDifference, 0.02)

        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5))
        app.terminate()
        let relaunched = startApp()
        openReader("library.local.pdf", in: relaunched)
        assertPDFPage(2, in: relaunched)
        XCTAssertLessThan(relaunched.buttons["Previous page"].frame.midX, relaunched.buttons["Next page"].frame.midX)

        let recognizeAgain = relaunched.buttons["pdf.recognize"]
        XCTAssertTrue(recognizeAgain.waitForExistence(timeout: 5))
        recognizeAgain.tap()
        let restoredSource = relaunched.staticTexts["pdf.text-source"]
        XCTAssertTrue(restoredSource.waitForExistence(timeout: 35))
        XCTAssertEqual(restoredSource.label, "Recognized on this device")
        let restoredCanvas = relaunched.descendants(matching: .any).matching(identifier: "pdf.canvas").firstMatch
        XCTAssertLessThan(pdfCanvasDifference(reading, try pdfCanvasSample(restoredCanvas)), fitDifference * 0.65)
        let beforeSelection = try pdfCenterBluePixels(restoredCanvas)
        restoredCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let restoredPopup = lookupCard(in: relaunched)
        XCTAssertTrue(text(in: restoredPopup, containing: definition).waitForExistence(timeout: 8))
        assertLookupNearPDFWord(restoredPopup, canvas: restoredCanvas)
        XCTAssertGreaterThan(try pdfCenterBluePixels(restoredCanvas), beforeSelection + 8,
                             "The active highlight should cover the scanned word at the tap.")
        attach("reader-pdf-ocr-resumed")
    }

    @MainActor
    private func pdfCenterBluePixels(_ canvas: XCUIElement) throws -> Int {
        let image = try XCTUnwrap(canvas.screenshot().image.cgImage)
        let area = CGRect(x: Double(image.width) * 0.44, y: Double(image.height) * 0.47,
                          width: Double(image.width) * 0.12, height: Double(image.height) * 0.06)
        let center = try XCTUnwrap(image.cropping(to: area.integral))
        let size = 24
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                              bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(center, in: CGRect(x: 0, y: 0, width: size, height: size))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return stride(from: 0, to: size * size * 4, by: 4).count {
            Int(bytes[$0 + 2]) - Int(bytes[$0]) > 28
        }
    }

    @MainActor
    func testPDFReaderResumesVisibleAreaAfterClosingAndRelaunching() throws {
        let app = startApp()
        openReader("readers.pdf", in: app)
        app.buttons["pdf.test-open"].tap()
        assertPDFPage(1, in: app)
        let canvas = app.descendants(matching: .any).matching(identifier: "pdf.canvas").firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))

        let fit = try pdfCanvasSample(canvas)
        canvas.pinch(withScale: 2.2, velocity: 1.0)
        let zoomed = try pdfCanvasSample(canvas)
        let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.72))
        start.press(forDuration: 0.06, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -140)),
                    withVelocity: .slow, thenHoldForDuration: 0)
        assertPDFPage(1, in: app)
        let reading = try pdfCanvasSample(canvas)
        let fitDifference = pdfCanvasDifference(fit, reading)
        let panDifference = pdfCanvasDifference(zoomed, reading)
        guard fitDifference > 0.02, panDifference > 0.02 else {
            XCTFail("Pinch and pan must show a different reading area. Fit: \(fitDifference), pan: \(panDifference).")
            return
        }
        let tolerance = min(fitDifference, panDifference) * 0.55

        app.navigationBars.buttons.firstMatch.tap()
        openReader("library.local.pdf", in: app)
        assertPDFPage(1, in: app)
        let reopened = try pdfCanvasSample(canvas)
        XCTAssertLessThan(pdfCanvasDifference(reading, reopened), tolerance)

        app.terminate()
        let relaunched = startApp()
        openReader("library.local.pdf", in: relaunched)
        assertPDFPage(1, in: relaunched)
        let relaunchedCanvas = relaunched.descendants(matching: .any).matching(identifier: "pdf.canvas").firstMatch
        let restored = try pdfCanvasSample(relaunchedCanvas)
        XCTAssertLessThan(pdfCanvasDifference(reading, restored), tolerance)
        attach("reader-pdf-resumed-position")
    }

    @MainActor
    private func pdfCanvasSample(_ canvas: XCUIElement) throws -> [UInt8] {
        // Sample the rendered PDF so this also works for image pages and stays independent of PDFKit's text accessibility.
        let image = try XCTUnwrap(canvas.screenshot().image.cgImage)
        let width = 96
        let height = 128
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.interpolationQuality = .medium
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(UIColor.white.cgColor)
        context.fill(bounds)
        context.draw(image, in: bounds)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: width * height))
    }

    private func pdfCanvasDifference(_ first: [UInt8], _ second: [UInt8]) -> Double {
        let sum = zip(first, second).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(sum) / (255 * Double(first.count))
    }

    @MainActor
    func testVideoPlaybackUpdatesTappableSubtitlesAndSavesWord() {
        let app = startMediaReader("readers.subtitles")
        app.buttons["video.test-open"].tap()
        let current = app.descendants(matching: .any).matching(identifier: "video.current-subtitles").firstMatch
        XCTAssertTrue(current.buttons["cedar"].waitForExistence(timeout: 10))

        let play = app.buttons["video.play"]
        XCTAssertTrue(play.exists)
        play.tap()
        let harbor = current.buttons["harbor"]
        XCTAssertTrue(harbor.waitForExistence(timeout: 12))
        XCTAssertFalse(current.buttons["cedar"].exists)
        harbor.tap()

        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "A protected stretch of water where vessels can moor.").waitForExistence(timeout: 8))
        XCTAssertTrue(popup.buttons["lookup.expand"].exists)
        tapSaveWord(popup, language: "en", in: app)
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        dismissMediaLookup(in: app, definition: "A protected stretch of water where vessels can moor.")
        assertSavedReaderWord(current.buttons["harbor"])
        attach("reader-video-subtitles")

        app.tabBars.buttons["Learning"].tap()
        app.buttons["learning.start-review"].tap()
        XCTAssertTrue(learningText(in: app, id: "review.term", label: "harbor").waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["review.excerpt"].exists)
        app.buttons["review.show-answer"].tap()
        let excerpt = app.staticTexts["review.excerpt"]
        XCTAssertTrue(excerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(excerpt.label, "A blue square slides toward the harbor.")

        app.terminate()
        let relaunched = startApp()
        openReader("library.local.video", in: relaunched)
        let restored = relaunched.descendants(matching: .any).matching(identifier: "video.current-subtitles").firstMatch
        XCTAssertTrue(restored.buttons["cedar"].waitForExistence(timeout: 10))
        XCTAssertTrue(relaunched.buttons["video.play"].exists)
    }

    @MainActor
    func testLibraryReadsStandaloneTranscriptWithoutPlayback() {
        let app = startMediaReader("readers.subtitles")
        app.buttons["video.test-transcript"].tap()
        let word = app.buttons["cedar"]
        XCTAssertTrue(word.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Transcript without playback synchronization"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "video.current-subtitles").firstMatch.exists)
        XCTAssertFalse(app.buttons["video.play"].exists)
        attach("reader-standalone-transcript")
        word.tap()
        XCTAssertTrue(text(in: lookupCard(in: app), containing: "A conifer with aromatic timber.").waitForExistence(timeout: 8))
    }

    @MainActor
    func testBrowserChromeTabsBookmarkHistoryAndPrivateRelaunch() {
        let app = startApp()
        for name in ["Browser", "Library", "Learning", "Settings"] {
            XCTAssertTrue(app.tabBars.buttons[name].exists)
        }
        XCTAssertEqual(app.tabBars.buttons.count, 4)
        XCTAssertFalse(app.navigationBars["Browlingo"].exists)
        let address = app.textFields["browser.address"]
        XCTAssertTrue(address.exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        XCTAssertTrue(app.buttons["Forward"].exists)
        attach("browser-address-bar")

        let menu = app.buttons["browser.page-tools"]
        menu.tap()
        XCTAssertTrue(app.buttons["Tabs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Bookmarks"].exists)
        XCTAssertTrue(app.buttons["History"].exists)
        XCTAssertTrue(app.buttons["Add to Reading List"].exists)
        attach("browser-menu")
        app.buttons["Add Bookmark"].tap()
        menu.tap()
        app.buttons["Bookmarks"].tap()
        XCTAssertTrue(app.buttons["Reading fixture"].waitForExistence(timeout: 6))
        app.buttons["page-tools.done"].tap()

        app.webViews.links["Find cedar here"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        app.buttons["Back"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].waitForExistence(timeout: 5))
        app.buttons["Forward"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        app.buttons["Back"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].waitForExistence(timeout: 5))

        let start = address.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: 105))
        start.press(forDuration: 0.03, thenDragTo: end)
        XCTAssertTrue(app.buttons["browser.new-tab"].waitForExistence(timeout: 5))
        attach("browser-tabs")
        app.buttons["browser.new-tab"].tap()
        XCTAssertTrue(app.staticTexts["Open a website"].waitForExistence(timeout: 5))
        XCTAssertEqual(address.placeholderValue, "Address or search")
        attach("browser-address-placeholder")
        enterFixtureAddress("TestDestination.html", in: app)
        let destination = app.webViews.staticTexts["Linked destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 8))

        menu.tap()
        app.buttons["Tabs"].tap()
        app.buttons["browser.new-private-tab"].tap()
        XCTAssertTrue(app.staticTexts["Open a website"].waitForExistence(timeout: 5))
        enterFixtureAddress("TestEnglishInflectionPage.html", in: app)
        XCTAssertTrue(app.webViews.staticTexts["English inflection fixture"].waitForExistence(timeout: 8))
        menu.tap()
        XCTAssertFalse(app.buttons["History"].isEnabled)
        XCTAssertFalse(app.buttons["Bookmarks"].isEnabled)
        app.terminate()

        let reopened = startApp(restoredPage: "Linked destination")
        guard openRestoredTabs(in: reopened) else {
            XCTFail("The Tabs menu command did not present the restored tab list.")
            return
        }
        XCTAssertTrue(reopened.buttons["browser.new-private-tab"].exists)
        let normalTabs = reopened.buttons.matching(identifier: "browser.close-normal-tab")
        XCTAssertEqual(normalTabs.count, 2)
        XCTAssertTrue(normalTabs.matching(NSPredicate(format: "label == %@", "Close Reading fixture")).firstMatch.exists)
        XCTAssertTrue(normalTabs.matching(NSPredicate(format: "label == %@", "Close Linked destination")).firstMatch.exists)
        XCTAssertEqual(reopened.buttons.matching(identifier: "browser.close-private-tab").count, 0)
        reopened.buttons["page-tools.done"].tap()
        reopened.buttons["browser.page-tools"].tap()
        reopened.buttons["History"].tap()
        XCTAssertTrue(reopened.buttons["Linked destination"].waitForExistence(timeout: 6))
        XCTAssertFalse(reopened.buttons["English inflection fixture"].exists)
        reopened.buttons["page-tools.done"].tap()
        reopened.buttons["browser.page-tools"].tap()
        reopened.buttons["Bookmarks"].tap()
        XCTAssertTrue(reopened.buttons["Reading fixture"].waitForExistence(timeout: 6))
        reopened.buttons["page-tools.done"].tap()

        reopened.tabBars.buttons["Library"].tap()
        XCTAssertTrue(reopened.buttons["readers.publications"].waitForExistence(timeout: 5))
        XCTAssertTrue(reopened.buttons["readers.pdf"].exists)
        XCTAssertTrue(reopened.buttons["readers.subtitles"].exists)
        attach("library-home")
        showSettingsHome(in: reopened)
        let current = profilePicker(in: reopened, id: "profile.active", value: "Default")
        let importer = reopened.buttons["settings.import-dictionary"]
        let assignments = reopened.buttons["profile.dictionaries"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.isHittable)
        XCTAssertTrue(importer.isHittable)
        XCTAssertTrue(assignments.isHittable)
        XCTAssertEqual(importer.label, "Import Dictionary…")
        XCTAssertLessThan(current.frame.midY, importer.frame.midY)
        XCTAssertLessThan(importer.frame.midY, assignments.frame.midY)
        let header = reopened.descendants(matching: .any).matching(identifier: "settings.profile-section").firstMatch
        let management = reopened.buttons["settings.profiles"]
        XCTAssertTrue(header.exists)
        XCTAssertTrue(management.isHittable)
        XCTAssertEqual(current.label, "Current Profile")
        XCTAssertEqual(management.label, "Manage Profiles")
        XCTAssertLessThan(header.frame.midY, current.frame.midY)
        XCTAssertLessThan(current.frame.midY, management.frame.midY)
        XCTAssertLessThan(management.frame.midY, importer.frame.midY)
        attach("settings-home")
    }

    @MainActor
    private func openRestoredTabs(in app: XCUIApplication) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").firstMatch
        let tools = app.buttons["browser.page-tools"]
        // The menu identifier can appear on a zero-frame Any node before XCTest resolves the native button.
        let command = app.buttons["browser.tabs-command"]
        let title = app.navigationBars["Tabs"]
        let done = app.buttons["page-tools.done"]

        for _ in 0..<2 {
            guard app.wait(for: .runningForeground, timeout: 10) else { return false }
            if banner.exists, !banner.waitForNonExistence(timeout: 15) { return false }
            if title.exists && done.exists { return true }

            if !command.exists {
                guard tools.waitForExistence(timeout: 5), tools.isHittable else { continue }
                tools.tap()
            }

            guard command.waitForExistence(timeout: 8), command.isEnabled else { continue }
            command.tap()
            if title.waitForExistence(timeout: 10), done.waitForExistence(timeout: 5) { return true }
            // An interrupted tap can leave the same menu open. Resolve its action again before reopening it.
        }
        return false
    }

    @MainActor
    func testClearedHistoryStaysEmptyWhenRestoringATab() {
        let app = startApp()
        app.buttons["browser.page-tools"].tap()
        app.buttons["History"].tap()
        XCTAssertTrue(app.buttons["Reading fixture"].waitForExistence(timeout: 5))
        app.navigationBars["History"].buttons["Clear History"].tap()
        let confirm = app.sheets.buttons["Clear History"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["No history"].waitForExistence(timeout: 5))
        app.buttons["page-tools.done"].tap()
        app.terminate()

        let reopened = startApp(restoredPage: "Reading fixture")
        XCTAssertTrue(reopened.buttons["Reload"].waitForExistence(timeout: 5))
        reopened.buttons["browser.page-tools"].tap()
        reopened.buttons["History"].tap()
        XCTAssertTrue(reopened.staticTexts["No history"].waitForExistence(timeout: 5))
        XCTAssertFalse(reopened.buttons["Reading fixture"].exists)
        reopened.buttons["page-tools.done"].tap()

        reopened.webViews.links["Find cedar here"].tap()
        XCTAssertTrue(reopened.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        reopened.buttons["browser.page-tools"].tap()
        reopened.buttons["History"].tap()
        XCTAssertTrue(reopened.buttons["Linked destination"].waitForExistence(timeout: 5))
        XCTAssertFalse(reopened.buttons["Reading fixture"].exists)
        XCTAssertFalse(reopened.staticTexts["No history"].exists)
    }

    @MainActor
    func testWordsUseExplicitIndexLanguageWithBaiduAndInflectionOff() {
        let app = startApp(wordIndex: true)
        prepareIndexProfile("Chinese Study", provider: "Baidu", in: app)
        app.tabBars.buttons["Learning"].tap()
        createLanguageDeck("Chinese", tag: "zh-Hans", in: app)
        app.tabBars.buttons["Browser"].tap()

        app.buttons["browser.page-tools"].tap()
        app.buttons["Look Up Word"].tap()
        let field = app.textFields["browser.lookup-input"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("cedar\n")
        saveIndexDefinitions(["A conifer with aromatic timber."], language: "zh-Hans", in: app)
        attach("browser-manual-word-lookup")
        app.buttons["page-tools.done"].tap()

        switchBrowserMode(in: app)
        app.webViews.staticTexts["重庆"].tap()
        saveIndexDefinitions(["The city where the river-route exercise begins."], language: "zh-Hans", in: app)
        dismissMediaLookup(in: app, definition: "The city where the river-route exercise begins.")

        app.tabBars.buttons["Learning"].tap()
        let fill = app.buttons["learning.test-index-rows"]
        XCTAssertTrue(fill.waitForExistence(timeout: 5))
        fill.tap()
        XCTAssertTrue(learningText(in: app, id: "learning.due", label: "20 due").waitForExistence(timeout: 10))
        app.buttons["learning.words"].tap()
        let rail = app.descendants(matching: .any).matching(identifier: "learning.word-index").firstMatch
        XCTAssertTrue(rail.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["learning.section.A"].exists)
        attach("learning-index-english")

        chooseIndexLanguage("Chinese Pinyin", in: app)
        let city = indexWord("重庆", reading: "chóng qìng", in: app)
        let chineseC = app.staticTexts["learning.section.C"]
        XCTAssertTrue(app.staticTexts["learning.section.A"].waitForExistence(timeout: 6))
        XCTAssertFalse(city.exists && city.isHittable)
        rail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.10)).tap()
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: city)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 6), .completed)
        XCTAssertTrue(chineseC.exists)
        XCTAssertLessThan(chineseC.frame.minY, city.frame.minY)
        XCTAssertEqual(rail.value as? String, "C")
        attach("learning-index-chinese")

        prepareIndexProfile("Japanese Study", provider: "Naver", in: app)
        app.tabBars.buttons["Learning"].tap()
        createLanguageDeck("Japanese", tag: "ja", in: app)
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "Japanese").waitForExistence(timeout: 5))

        app.tabBars.buttons["Browser"].tap()
        switchBrowserMode(in: app)
        app.webViews.staticTexts["生物"].tap()
        saveIndexDefinitions(["An organism capable of growing or reproducing.", "Food served before it is cooked."], in: app)
        dismissMediaLookup(in: app, definition: "An organism capable of growing or reproducing.")
        app.webViews.staticTexts["東京"].tap()
        saveIndexDefinitions(["The city at the end of the train-route exercise."], in: app)
        dismissMediaLookup(in: app, definition: "The city at the end of the train-route exercise.")

        app.tabBars.buttons["Learning"].tap()
        app.buttons["learning.words"].tap()
        let indexLanguage = app.buttons["learning.index-language"]
        XCTAssertTrue(indexLanguage.waitForExistence(timeout: 5))
        XCTAssertEqual(indexLanguage.value as? String, "English A–Z")
        chooseIndexLanguage("Japanese 五十音", in: app)
        let sa = app.staticTexts["learning.section.さ"]
        let na = app.staticTexts["learning.section.な"]
        let other = app.staticTexts["learning.section.#"]
        let seibutsu = indexWord("生物", reading: "せいぶつ", in: app)
        let namamono = indexWord("生物", reading: "なまもの", in: app)
        let legacy = indexWord("東京", in: app)
        for item in [sa, na, other, seibutsu, namamono, legacy] {
            XCTAssertTrue(item.waitForExistence(timeout: 6))
        }
        XCTAssertLessThan(sa.frame.minY, seibutsu.frame.minY)
        XCTAssertLessThan(seibutsu.frame.minY, na.frame.minY)
        XCTAssertLessThan(na.frame.minY, namamono.frame.minY)
        XCTAssertLessThan(namamono.frame.minY, other.frame.minY)
        XCTAssertLessThan(other.frame.minY, legacy.frame.minY)
        attach("learning-index-japanese")
    }

    @MainActor
    private func prepareIndexProfile(_ name: String, provider: String, in app: XCUIApplication) {
        createProfile(name, in: app)
        chooseProfileOption(in: app, picker: "profile.search-engine", option: provider)
        XCTAssertTrue(profilePicker(in: app, id: "profile.search-engine", value: provider).waitForExistence(timeout: 5))
        assertProviderDefaultLanguage(in: app)
        XCTAssertTrue(profilePicker(in: app, id: "profile.inflection-language", value: "Exact matches only").exists)

        openSettings(.installedDictionaries, in: app)
        let installed = app.staticTexts["Browlingo Index Fixture"]
        if !installed.exists { app.buttons["Import test dictionary"].tap() }
        XCTAssertTrue(installed.waitForExistence(timeout: 10))
        openSettings(.assignments, in: app)
        let dictionary = app.switches["dictionary.use.Browlingo Index Fixture"]
        XCTAssertTrue(dictionary.waitForExistence(timeout: 10))
        if dictionary.value as? String != "1" { dictionary.tap() }
        let enabled = app.switches.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "dictionary.use.Browlingo Index Fixture", "1"
        )).firstMatch
        XCTAssertTrue(enabled.waitForExistence(timeout: 10))
        app.tabBars.buttons["Browser"].tap()
        enterFixtureAddress("TestStudyIndexPage.html", in: app)
        XCTAssertTrue(app.webViews.staticTexts["Study word fixture"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func saveIndexDefinitions(_ definitions: [String], language: String = "ja", in app: XCUIApplication) {
        let popup = lookupCard(in: app)
        if definitions.count > 1 {
            popup.buttons["lookup.expand"].tap()
            XCTAssertTrue(app.navigationBars["Dictionary lookup"].waitForExistence(timeout: 5))
        }
        for definition in definitions {
            XCTAssertTrue(text(in: popup, containing: definition).waitForExistence(timeout: 6))
        }
        for expected in 1...definitions.count {
            let save = popup.buttons.matching(identifier: "Save word").firstMatch
            XCTAssertTrue(save.waitForExistence(timeout: 5))
            tapSaveWord(popup, language: language, in: app)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == %d", expected),
                                                  object: popup.buttons.matching(identifier: "Saved"))
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 5), .completed)
        }
        if definitions.count > 1 {
            popup.buttons["lookup.close"].tap()
            XCTAssertTrue(app.navigationBars["Dictionary lookup"].waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    private func tapSaveWord(_ popup: XCUIElement, language: String, in app: XCUIApplication,
                             captureLanguage: Bool = false) {
        popup.buttons.matching(identifier: "Save word").firstMatch.tap()
        let assignment = app.navigationBars["Assign Deck Language"]
        if assignment.waitForExistence(timeout: 1.5) {
            let save = app.buttons["language.save"]
            XCTAssertFalse(save.isEnabled)
            enterLanguageTag(language, in: app)
            XCTAssertTrue(save.isEnabled)
            if captureLanguage { attach("learning-assign-deck-language") }
            save.tap()
            XCTAssertTrue(assignment.waitForNonExistence(timeout: 5))
        } else if captureLanguage {
            XCTFail("First save must ask for the front language of an unassigned deck.")
        }
    }

    @MainActor
    private func enterLanguageTag(_ tag: String, in app: XCUIApplication) {
        let field = app.textFields["language.tag"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(tag)
    }

    @MainActor
    private func createLanguageDeck(_ name: String, tag: String, in app: XCUIApplication, capture: Bool = false) {
        let add = app.buttons["learning.new-deck"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(app.navigationBars["New deck"].waitForExistence(timeout: 5))
        let nameField = app.textFields["Deck name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        nameField.typeText(name)
        let create = app.buttons["learning.create-deck"]
        XCTAssertFalse(create.isEnabled)
        enterLanguageTag(tag, in: app)
        XCTAssertTrue(create.isEnabled)
        if capture { attach("learning-new-language-deck") }
        create.tap()
    }

    @MainActor
    private func chooseIndexLanguage(_ language: String, in app: XCUIApplication) {
        app.buttons["learning.index-language"].tap()
        let option = app.buttons[language]
        if !option.waitForExistence(timeout: 1) {
            let choices = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Index language", "learning.index-language")).firstMatch
            if choices.exists && choices.isHittable { choices.tap() }
        }
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
    }

    @MainActor
    private func indexWord(_ term: String, reading: String = "", in app: XCUIApplication) -> XCUIElement {
        let words = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "learning.word", term, reading.isEmpty ? term : reading
        ))
        return words.firstMatch
    }

    @MainActor
    private func enterFixtureAddress(_ name: String, in app: XCUIApplication) {
        let address = app.textFields["browser.address"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.tap()
        address.typeText("https://browlingo-fixture.invalid/\(name)\n")
    }

    private enum SettingsDestination: String {
        case installedDictionaries = "Installed Dictionaries"
        case assignments = "Dictionary Assignments"
        case languagePacks = "Language packs"

        var identifier: String {
            switch self {
            case .installedDictionaries: "settings.dictionaries"
            case .assignments: "profile.dictionaries"
            case .languagePacks: "profile.language-packs"
            }
        }
    }

    @MainActor
    private func showSettingsHome(in app: XCUIApplication) {
        let tab = app.tabBars.buttons["Settings"]
        if !tab.isSelected { tab.tap() }
        let home = app.navigationBars["Settings"]
        if !home.exists {
            let back = app.navigationBars.buttons["Settings"]
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            back.tap()
        }
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        let profile = app.buttons["profile.active"]
        revealSettingsRow(profile, scrollingDown: false, in: app)
    }

    @MainActor
    private func openSettings(_ destination: SettingsDestination, in app: XCUIApplication) {
        let tab = app.tabBars.buttons["Settings"]
        if !tab.isSelected { tab.tap() }
        let screen = app.navigationBars[destination.rawValue]
        if screen.exists { return }
        showSettingsHome(in: app)
        let target = app.buttons[destination.identifier]
        // XCTest can scroll an existing row into view when tapping it.
        revealSettingsRow(target, scrollingDown: true, in: app, requireHittable: false)
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.tap()
        XCTAssertTrue(screen.waitForExistence(timeout: 5))
    }

    @MainActor
    private func revealSettingsRow(_ row: XCUIElement, scrollingDown: Bool, in app: XCUIApplication,
                                   requireHittable: Bool = true) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollingDown ? 0.76 : 0.33))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollingDown ? 0.33 : 0.76))
        for _ in 0..<3 where !row.isHittable {
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        if requireHittable { XCTAssertTrue(row.isHittable) }
    }

    @MainActor
    private func openProfileManagement(in app: XCUIApplication) {
        showSettingsHome(in: app)
        let manage = app.buttons["settings.profiles"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertTrue(manage.isHittable)
        manage.tap()
        XCTAssertTrue(app.navigationBars["Manage Profiles"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func openLanguageSearch(in app: XCUIApplication) {
        showSettingsHome(in: app)
        let link = app.buttons["profile.language-search"]
        revealSettingsRow(link, scrollingDown: true, in: app)
        link.tap()
        XCTAssertTrue(app.navigationBars["Search by Language"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func verifyLanguageSearchSettings(in app: XCUIApplication) {
        openLanguageSearch(in: app)
        for provider in ["Google", "Naver"] {
            app.buttons["search.add-option"].tap()
            enterLanguageTag("KO", in: app)
            if provider != "Google" {
                chooseProfileOption(in: app, picker: "search.new-engine", option: provider)
            }
            app.buttons["search.create-option"].tap()
            XCTAssertTrue(searchOption(provider.lowercased(), value: "Off", in: app).waitForExistence(timeout: 5))
        }
        let googleOff = searchOption("google", value: "Off", in: app)
        let naverOff = searchOption("naver", value: "Off", in: app)
        let naverOn = searchOption("naver", value: "On", in: app)
        XCTAssertTrue(googleOff.isHittable)
        googleOff.tap()
        XCTAssertTrue(searchOption("google", value: "On", in: app).waitForExistence(timeout: 5))
        let filter = app.buttons["search.result-language.ko"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(naverOff.isHittable)
        naverOff.tap()
        XCTAssertTrue(naverOn.waitForExistence(timeout: 5))
        XCTAssertTrue(googleOff.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.waitForNonExistence(timeout: 5))
        attach("settings-language-search")
        showSettingsHome(in: app)
    }

    @MainActor
    private func searchOption(_ engine: String, value: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true AND value == %@",
                                        "search.option.ko.\(engine)", value)).firstMatch
    }

    @MainActor
    private func deckLinkAction(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true AND label == %@",
                                        "learning.deck-link", label)).firstMatch
    }

    @MainActor
    private func assertDictionaryFilePicker(in app: XCUIApplication) {
        let importer = app.buttons["settings.import-dictionary"]
        XCTAssertTrue(importer.isHittable)
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertFalse(cancel.exists)
        importer.tap()
        // The first system Files presentation can take about 15 seconds on a CI simulator.
        XCTAssertTrue(cancel.waitForExistence(timeout: 25), "The dictionary Files picker did not open.")
        XCTAssertTrue(cancel.isHittable)
        attach("settings-dictionary-file-picker")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(importer.isHittable)
    }

    @MainActor
    private func createProfile(_ name: String, in app: XCUIApplication) {
        openProfileManagement(in: app)
        app.buttons["profile.new"].tap()
        let form = app.alerts["New profile"]
        let field = form.textFields["Profile name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        form.buttons["Create"].tap()
        XCTAssertTrue(app.buttons["Rename \(name)"].waitForExistence(timeout: 5))
        showSettingsHome(in: app)
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: name).waitForExistence(timeout: 5))
    }

    @MainActor
    private func switchBrowserMode(in app: XCUIApplication) {
        app.buttons["browser.page-tools"].tap()
        let current = app.buttons["browser.page-tools"].value as? String
        let mode = app.buttons[current == "Reading Mode" ? "Reading Mode" : "Browsing Mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
    }

    @MainActor
    private func dismissBrowserMenu(in app: XCUIApplication) {
        app.buttons["Back"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor
    private func dismissMediaLookup(in app: XCUIApplication, definition: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let close = app.buttons["lookup.close"]
        guard close.waitForExistence(timeout: 5), close.isHittable else {
            XCTFail("The dictionary close button was not available.", file: file, line: line)
            return
        }
        close.tap()

        XCTAssertTrue(app.buttons["lookup.close"].waitForNonExistence(timeout: 5),
                      "The dictionary close button remained after tapping it.", file: file, line: line)
        XCTAssertTrue(text(in: app, containing: definition).waitForNonExistence(timeout: 5),
                      "The definition remained visible after dismissal.", file: file, line: line)
    }

    @MainActor
    private func assertSavedReaderWord(_ word: XCUIElement) {
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Saved, not reviewed"), object: word)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 5), .completed)
    }

    @MainActor
    private func assertPDFPage(_ page: Int, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let caption = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                           "pdf.page", "Page \(page) of 2")).firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout: 5), file: file, line: line)
    }

    @MainActor
    private func assertLookupNearPDFWord(_ popup: XCUIElement, canvas: XCUIElement,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(popup.buttons["lookup.expand"].exists, file: file, line: line)
        let word = CGPoint(x: canvas.frame.midX, y: canvas.frame.midY)
        let card = popup.frame
        XCTAssertFalse(card.contains(word), file: file, line: line)
        let distance = min(abs(card.minY - word.y), abs(card.maxY - word.y))
        XCTAssertLessThan(distance, 64, file: file, line: line)
    }

    @MainActor
    private func startMediaReader(_ identifier: String) -> XCUIApplication {
        let app = startApp()
        openSettings(.installedDictionaries, in: app)
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        openReader(identifier, in: app)
        return app
    }

    @MainActor
    private func openReader(_ identifier: String, in app: XCUIApplication) {
        app.tabBars.buttons["Library"].tap()
        let reader = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 5))
        reader.tap()
    }

    @MainActor
    private func profilePicker(in app: XCUIApplication, id: String, value: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true AND (value == %@ OR label CONTAINS %@)",
                                         id, value, value)).firstMatch
    }

    @MainActor
    private func assertProviderDefaultLanguage(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let providerDefault = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label == %@ AND value == %@",
            "profile.provider-language", "Results language", "Provider default"
        )).firstMatch
        XCTAssertTrue(providerDefault.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "profile.results-language").firstMatch.exists,
                       file: file, line: line)
    }

    @MainActor
    private func chooseProfileOption(in app: XCUIApplication, picker: String, option: String) {
        let button = app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true", picker)).firstMatch
        if app.navigationBars["Settings"].exists {
            revealSettingsRow(app.buttons[picker], scrollingDown: picker != "profile.active", in: app)
        }
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        if picker == "profile.active" {
            tapProfileValue(button)
        } else {
            button.tap()
        }
        let item = app.buttons[option].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    @MainActor
    private func assertReaderHighlight(in app: XCUIApplication, summary: String = "1 highlight visible") {
        app.buttons["reader.highlights"].tap()
        let marks = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "highlights.status", summary
        )).firstMatch
        XCTAssertTrue(marks.waitForExistence(timeout: 8))
    }

    @MainActor
    private func lookupCard(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", "lookup.card")).firstMatch
    }

    @MainActor
    private func text(in element: XCUIElement, containing value: String) -> XCUIElement {
        element.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    @MainActor
    private func tapGlossaryWord(_ word: String, in element: XCUIElement) throws {
        let glossary = element.label
        let range = try XCTUnwrap(glossary.range(of: word))
        let frame = element.frame
        // Match the expanded glossary's TextKit layout to target the word after wrapping.
        let storage = NSTextStorage(string: glossary, attributes: [.font: UIFont.preferredFont(forTextStyle: .body)])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(range, in: glossary), actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        XCTAssertFalse(rect.isEmpty)
        XCTAssertTrue(CGRect(origin: .zero, size: frame.size).contains(point))
        element.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
    }

    @MainActor
    private func learningText(in app: XCUIApplication, id: String, label: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@", id, label)).firstMatch
    }

    @MainActor
    private func attach(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
