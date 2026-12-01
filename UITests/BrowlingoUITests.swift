import XCTest

final class BrowlingoUITests: XCTestCase {
    private var libraryID = UUID().uuidString

    @MainActor
    private func startApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["BROWLINGO_TEST_LIBRARY"] = libraryID
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    func testReadingLookupSaveAndPersistence() {
        let app = startApp()
        app.tabBars.buttons["Dictionaries"].tap()
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        attach("dictionaries-after-import")

        app.tabBars.buttons["Learning"].tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        let addDeck = app.buttons["learning.new-deck"]
        XCTAssertTrue(addDeck.waitForExistence(timeout: 5))
        addDeck.tap()
        let newDeck = app.alerts["New deck"]
        let deckName = newDeck.textFields["Deck name"]
        XCTAssertTrue(deckName.waitForExistence(timeout: 5))
        deckName.tap()
        deckName.typeText("English")
        newDeck.buttons["Create"].tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "English").waitForExistence(timeout: 5))
        app.buttons["learning.deck.General"].tap()
        XCTAssertTrue(learningText(in: app, id: "learning.selected-deck", label: "General").waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()

        let mode = app.buttons["browser.mode"]
        XCTAssertEqual(mode.label, "Browsing Mode")
        mode.tap()
        XCTAssertEqual(mode.label, "Reading Mode")

        let link = app.webViews.links["Find cedar here"]
        let popup = lookupCard(in: app)
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertFalse(popup.exists)
        attach("browser-reading-page")
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        let definition = text(in: popup, containing: "An evergreen tree.")
        XCTAssertTrue(definition.waitForExistence(timeout: 5))
        XCTAssertTrue(popup.staticTexts["cedar"].exists)
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Linked destination"].exists)
        attach("reading-dictionary-popup")

        let saveDeck = popup.buttons["lookup.save-deck"]
        XCTAssertTrue(saveDeck.waitForExistence(timeout: 5))
        saveDeck.tap()
        let english = app.buttons["English"].firstMatch
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        english.tap()
        let selectedDestination = popup.buttons.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "lookup.save-deck", "English"
        )).firstMatch
        XCTAssertTrue(selectedDestination.waitForExistence(timeout: 5))
        popup.buttons["Save word"].tap()
        XCTAssertTrue(popup.buttons["Saved"].waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let word = app.webViews.staticTexts["harbor"]
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        word.tap()
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "A sheltered place for boats.").waitForExistence(timeout: 5))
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
        XCTAssertTrue(learningText(in: relaunched, id: "review.term", label: "cedar").waitForExistence(timeout: 5))
        XCTAssertFalse(relaunched.staticTexts["review.answer"].exists)
        XCTAssertFalse(relaunched.buttons["review.rating.good"].exists)
        attach("learning-review-front")
        relaunched.buttons["review.show-answer"].tap()
        let answer = relaunched.staticTexts["review.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        XCTAssertTrue(answer.label.contains("An evergreen tree."))
        attach("learning-review-back")

        relaunched.buttons["review.rating.good"].tap()
        XCTAssertTrue(relaunched.staticTexts["review.next-date"].waitForExistence(timeout: 5))
        let done = relaunched.buttons["review.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(learningText(in: relaunched, id: "learning.due", label: "0 due").waitForExistence(timeout: 5))
        attach("learning-decks")

        relaunched.terminate()
        let persisted = startApp()
        persisted.tabBars.buttons["Learning"].tap()
        XCTAssertTrue(learningText(in: persisted, id: "learning.selected-deck", label: "English").waitForExistence(timeout: 5))
        XCTAssertTrue(learningText(in: persisted, id: "learning.due", label: "0 due").waitForExistence(timeout: 5))
        XCTAssertTrue(persisted.staticTexts["review.next-date"].exists)
        persisted.tabBars.buttons["Dictionaries"].tap()
        XCTAssertTrue(persisted.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testBrowsingFollowsLinkOnSingleTap() {
        let app = startApp()
        let link = app.webViews.links["Find cedar here"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["browser.mode"].label, "Browsing Mode")
        link.tap()
        XCTAssertTrue(app.webViews.staticTexts["Linked destination"].waitForExistence(timeout: 5))
        XCTAssertFalse(lookupCard(in: app).exists)
        attach("browsing-link-destination")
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
