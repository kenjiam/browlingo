import XCTest

final class BrowlingoUITests: XCTestCase {
    private var libraryID = UUID().uuidString

    @MainActor
    private func startApp(japanese: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launchEnvironment["BROWLINGO_TEST_LIBRARY"] = libraryID
        if japanese { app.launchEnvironment["BROWLINGO_TEST_JAPANESE"] = "1" }
        app.launch()
        let title = japanese ? "Japanese reading fixture" : "Reading fixture"
        XCTAssertTrue(app.webViews.staticTexts[title].waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    func testReadingModeLooksUpJapaneseInflectionFromStemAndSuffix() {
        let app = startApp(japanese: true)
        app.tabBars.buttons["Dictionaries"].tap()
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Japanese Fixture"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Browser"].tap()
        app.buttons["browser.mode"].tap()

        let popup = lookupCard(in: app)
        let inflected = app.webViews.staticTexts["駅に行った。"]
        XCTAssertTrue(inflected.waitForExistence(timeout: 5))
        for offset in [CGFloat(0.42), CGFloat(0.59)] {
            inflected.coordinate(withNormalizedOffset: CGVector(dx: offset, dy: 0.5)).tap()
            XCTAssertTrue(popup.staticTexts["行く"].waitForExistence(timeout: 5))
            XCTAssertTrue(text(in: popup, containing: "To go to the station.").exists)
            XCTAssertFalse(text(in: popup, containing: "A row in a table.").exists)
            popup.buttons["Close definition"].tap()
            XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        }
        let standalone = app.webViews.staticTexts["行"]
        standalone.tap()
        XCTAssertTrue(text(in: popup, containing: "A row in a table.").waitForExistence(timeout: 5))
        popup.buttons["Close definition"].tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))

        let negative = app.webViews.staticTexts["食べなかった"]
        XCTAssertTrue(negative.waitForExistence(timeout: 5))
        negative.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
        XCTAssertTrue(popup.staticTexts["食べる"].waitForExistence(timeout: 5))
        XCTAssertTrue(text(in: popup, containing: "To eat a meal in this fixture.").exists)
        XCTAssertTrue(negative.exists)
        attach("reading-japanese-deinflection")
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
    func testPageAnalysisPrivateHighlightsAndReadingList() {
        let app = startApp()
        app.tabBars.buttons["Dictionaries"].tap()
        app.buttons["Import test dictionary"].tap()
        XCTAssertTrue(app.staticTexts["Browlingo Test Dictionary"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Browser"].tap()
        app.buttons["browser.mode"].tap()
        let link = app.webViews.links["Find cedar here"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        let popup = lookupCard(in: app)
        XCTAssertTrue(text(in: popup, containing: "An evergreen tree.").waitForExistence(timeout: 5))
        XCTAssertTrue(app.webViews.staticTexts["Reading fixture"].exists)
        popup.buttons["Save word"].tap()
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

        let save = app.buttons["browser.save-page"]
        save.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "browser.save-page", "Page saved"
        )).firstMatch.waitForExistence(timeout: 8))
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
    func testProfilesPersistSearchSettingsAndDictionaryUse() {
        let app = startApp()
        app.tabBars.buttons["Dictionaries"].tap()
        app.buttons["Import test dictionary"].tap()
        let title = "Browlingo Test Dictionary"
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
        let dictionary = app.switches["dictionary.use.\(title)"]
        XCTAssertTrue(dictionary.waitForExistence(timeout: 5))
        XCTAssertEqual(dictionary.value as? String, "1")

        app.tabBars.buttons["Profiles"].tap()
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: "Default").waitForExistence(timeout: 5))
        app.buttons["profile.new"].tap()
        let form = app.alerts["New profile"]
        let name = form.textFields["Profile name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Island Study")
        form.buttons["Create"].tap()
        XCTAssertTrue(profilePicker(in: app, id: "profile.active", value: "Island Study").waitForExistence(timeout: 5))
        chooseProfileOption(in: app, picker: "profile.results-language", option: "English")
        XCTAssertTrue(profilePicker(in: app, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        chooseProfileOption(in: app, picker: "profile.search-engine", option: "Naver")
        XCTAssertTrue(profilePicker(in: app, id: "profile.search-engine", value: "Naver").waitForExistence(timeout: 5))
        let providerDefault = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label == %@ AND value == %@",
            "profile.provider-language", "Results language", "Provider default"
        )).firstMatch
        XCTAssertTrue(providerDefault.waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@", "profile.results-language"
        )).firstMatch.exists)
        chooseProfileOption(in: app, picker: "profile.search-engine", option: "Google")
        XCTAssertTrue(profilePicker(in: app, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        attach("profiles-search-settings")

        app.tabBars.buttons["Dictionaries"].tap()
        XCTAssertTrue(dictionary.waitForExistence(timeout: 5))
        XCTAssertEqual(dictionary.value as? String, "0")
        attach("profile-dictionary-settings")
        dictionary.tap()
        let enabledDictionary = app.switches.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "dictionary.use.\(title)", "1"
        )).firstMatch
        XCTAssertTrue(enabledDictionary.waitForExistence(timeout: 5))

        app.terminate()
        let relaunched = startApp()
        relaunched.tabBars.buttons["Profiles"].tap()
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.active", value: "Island Study").waitForExistence(timeout: 5))
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "English").exists)
        chooseProfileOption(in: relaunched, picker: "profile.active", option: "Default")
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "Automatic").waitForExistence(timeout: 5))
        chooseProfileOption(in: relaunched, picker: "profile.active", option: "Island Study")
        XCTAssertTrue(profilePicker(in: relaunched, id: "profile.results-language", value: "English").waitForExistence(timeout: 5))
        relaunched.tabBars.buttons["Dictionaries"].tap()
        let restored = relaunched.switches["dictionary.use.\(title)"]
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertEqual(restored.value as? String, "1")
    }

    @MainActor
    private func profilePicker(in app: XCUIApplication, id: String, value: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true AND (value == %@ OR label CONTAINS %@)",
                                         id, value, value)).firstMatch
    }

    @MainActor
    private func chooseProfileOption(in app: XCUIApplication, picker: String, option: String) {
        let button = app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true", picker)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        let item = app.buttons[option].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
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
