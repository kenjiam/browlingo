import Foundation
import SQLite3
import XCTest
@testable import Browlingo

final class LibraryTests: XCTestCase {
    func testJapaneseDeinflectionUsesVerbClassesAndRecognizesChains() async throws {
        try await withLibrary { _, library in
            _ = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            for (inflected, headword) in [
                ("食べなかった", "食べる"), ("書いて", "書く"), ("行った", "行く"),
                ("読みました", "読む"), ("勉強した", "勉強する"), ("来なかった", "来る"),
                ("高くなかった", "高い"), ("食べさせられなかった", "食べる"),
                ("読んでいませんでした", "読む"), ("読みたくなかった", "読む"),
                ("泳いだ", "泳ぐ"), ("遊んで", "遊ぶ"), ("買わなかった", "買う"),
                ("話しました", "話す"), ("よかった", "よい"), ("読めば", "読む"),
                ("たべなかった", "食べる"), ("来られなかった", "来る"),
            ] {
                let results = try await library.lookup([inflected])
                XCTAssertEqual(results.first?.term, headword, inflected)
                XCTAssertFalse(results.contains { $0.text.contains("intentionally") }, inflected)
            }
            let godanReading = try await library.lookup(["きって"])
            XCTAssertEqual(godanReading.map(\.term), ["切る"])
            let ichidanReading = try await library.lookup(["きて"])
            XCTAssertTrue(ichidanReading.contains { $0.term == "着る" })
            XCTAssertFalse(ichidanReading.contains { $0.term == "切る" })
            let irregularMismatch = try await library.lookup(["行いた"])
            XCTAssertTrue(irregularMismatch.isEmpty)
            let exactPotential = try await library.lookup(["読める"])
            XCTAssertEqual(exactPotential.map(\.term), ["読める"])
        }
    }

    func testJapaneseTapSpansRecoverInflectionBeforeShorterExactEntry() async throws {
        try await withLibrary { _, library in
            _ = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let text = "駅に行った"
            let stem = try await library.lookup(["行った", "行っ", "行"],
                                                japanese: JapaneseTapContext(text: text, offset: 2))
            XCTAssertEqual(stem.map(\.term), ["行く"])
            let suffix = try await library.lookup(["った", "っ"],
                                                  japanese: JapaneseTapContext(text: text, offset: 3))
            XCTAssertEqual(suffix.map(\.term), ["行く"])
            let standalone = try await library.lookup(["行"], japanese: JapaneseTapContext(text: "行", offset: 0))
            XCTAssertEqual(standalone.map(\.term), ["行"])
        }
    }

    func testJapaneseLookupPrioritizesExactSpanAndUsesEnabledProfileDictionaryOrder() async throws {
        try await withLibrary { directory, library in
            let first = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let second = try await library.importArchive(at: fixture("TestJapaneseSecondDictionary"))
            let exact = try await library.lookup(["書いて", "書い"])
            XCTAssertEqual(exact.map(\.term), ["書いて"])
            XCTAssertEqual(exact.first?.dictionary, second.title)
            let initial = try await library.lookup(["書きました"])
            XCTAssertEqual(initial.map(\.dictionary), [first.title, second.title])
            try await library.moveDictionary(second.id, up: true)
            let reordered = try await library.lookup(["書きました"])
            XCTAssertEqual(reordered.map(\.dictionary), [second.title, first.title])

            try await library.createProfile("Japanese study")
            let profiles = try await library.profiles()
            let alternate = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let disabled = try await alternate.lookup(["書いて"])
            XCTAssertTrue(disabled.isEmpty)
            try await alternate.setDictionary(first.id, enabled: true)
            let isolated = try await alternate.lookup(["書いて"])
            XCTAssertEqual(isolated.map(\.term), ["書く"])
            XCTAssertEqual(isolated.first?.dictionary, first.title)
        }
    }

    func testDiscardedInflectionMetadataRequiresReimportAndPreservesReviews() async throws {
        try await withLibrary { directory, library in
            let archive = try fixture("TestJapaneseDictionary")
            let imported = try await library.importArchive(at: archive)
            let values = try await library.lookup(["食べる"])
            let saved = try XCTUnwrap(values.first)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let cards = try await library.learningOverview(now: now)
            let deck = try XCTUnwrap(cards.selectedDeck)
            try await library.save(saved, to: deck.id, now: now)
            let pending = try await library.nextReview(in: deck.id, now: now)
            let reviewed = try XCTUnwrap(pending)
            let due = try await library.grade(reviewed, as: .good, now: now)
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                ALTER TABLE definitions DROP COLUMN inflection_classes;
                PRAGMA user_version = 3;
                """)

            let migrated = LocalLibrary(directory: directory)
            let exact = try await migrated.lookup(["食べる"])
            XCTAssertEqual(exact, [saved])
            let unavailable = try await migrated.lookup(["食べなかった"])
            XCTAssertTrue(unavailable.isEmpty)
            let unchanged = try await migrated.learningOverview(now: now)
            XCTAssertEqual(unchanged.selectedDeck?.cardCount, 1)
            XCTAssertEqual(unchanged.selectedDeck?.nextReview, due)
            let reimported = try await migrated.importArchive(at: archive)
            XCTAssertEqual(reimported.id, imported.id)
            let inflected = try await migrated.lookup(["食べなかった"])
            XCTAssertEqual(inflected.first?.term, "食べる")
            let retained = try await migrated.nextReview(in: deck.id, now: due)
            XCTAssertEqual(retained?.word, reviewed.word)
            XCTAssertEqual(retained?.intervalSeconds, 86_400)
        }
    }

    private func withLibrary(_ body: (URL, LocalLibrary) async throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory, LocalLibrary(directory: directory))
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: name, withExtension: "zip"))
    }

    func testImportAcrossBanksAndSearchByTermOrReading() async throws {
        try await withLibrary { _, library in
            let info = try await library.importArchive(at: fixture("TestDictionary"))
            XCTAssertEqual(info.title, "Browlingo Test Dictionary")
            XCTAssertEqual(info.count, 3)

            let first = try await library.lookup(["unlisted", "ＣＥＤＡＲ"])
            XCTAssertEqual(first.first?.term, "cedar")
            XCTAssertEqual(first.first?.text, "An evergreen tree.\nFixture definition.")

            let second = try await library.lookup(["harbor"])
            XCTAssertEqual(second.first?.text, "A sheltered place for boats.\nSafe landing.")
            XCTAssertFalse(second.first?.text.contains("example.invalid") ?? true)

            let byReading = try await library.lookup(["よみ"])
            XCTAssertEqual(byReading.first?.term, "読み")
            let noMatch = try await library.lookup(["missing"])
            XCTAssertTrue(noMatch.isEmpty)
        }
    }

    func testRejectCorruptOrNonZIP() throws {
        XCTAssertThrowsError(try DictionaryArchive(bytes: Data("bad archive".utf8)))
        var bytes = try Data(contentsOf: fixture("TestDictionary"))
        // Corrupt the first stored member's data while preserving both headers.
        let nameLength = Int(bytes[26]) + 256 * Int(bytes[27])
        let extraLength = Int(bytes[28]) + 256 * Int(bytes[29])
        bytes[30 + nameLength + extraLength] ^= 1
        let archive = try DictionaryArchive(bytes: bytes)
        XCTAssertThrowsError(try archive.read("index.json"))
    }

    func testFailedReplacementRollsBackBothBanks() async throws {
        try await withLibrary { _, library in
            let original = try await library.importArchive(at: fixture("TestDictionary"))
            do {
                _ = try await library.importArchive(at: fixture("MalformedDictionary"))
                XCTFail("Expected the malformed second bank to fail.")
            } catch DictionaryImportError.invalidData {}
            let dictionaries = try await library.dictionaries()
            let definitions = try await library.lookup(["cedar"])
            XCTAssertEqual(dictionaries, [original])
            XCTAssertEqual(definitions.first?.text, "An evergreen tree.\nFixture definition.")
        }
    }

    func testSavedDefinitionSurvivesReopenWithoutDuplicates() async throws {
        try await withLibrary { directory, library in
            _ = try await library.importArchive(at: fixture("TestDictionary"))
            let matches = try await library.lookup(["cedar"])
            let definition = try XCTUnwrap(matches.first)
            try await library.save(definition)
            try await library.save(definition)

            let reopened = LocalLibrary(directory: directory)
            let overview = try await reopened.learningOverview()
            let deck = try XCTUnwrap(overview.selectedDeck)
            let due = try await reopened.nextReview(in: deck.id)
            let dictionary = try await reopened.dictionaries()
            XCTAssertEqual(deck.cardCount, 1)
            XCTAssertEqual(deck.dueCount, 1)
            XCTAssertEqual(due?.word.term, "cedar")
            XCTAssertEqual(due?.word.text, definition.text)
            XCTAssertEqual(dictionary.first?.count, 3)
        }
    }

    func testLegacySavedWordsMigrateOnceIntoGeneralDeck() async throws {
        try await withLibrary { directory, library in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedLegacyLibrary(at: directory.appending(path: "library.sqlite"))

            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let overview = try await library.learningOverview(now: now)
            let deck = try XCTUnwrap(overview.selectedDeck)
            XCTAssertEqual(deck.name, "General")
            XCTAssertEqual(deck.cardCount, 1)
            XCTAssertEqual(deck.dueCount, 1)
            let next = try await library.nextReview(in: deck.id, now: now)
            let card = try XCTUnwrap(next)
            XCTAssertEqual(card.word, SavedWord(id: 7, term: "cedar", reading: "see-der",
                                                text: "An evergreen tree.", dictionary: "Legacy Fixture"))
            let due = try await library.grade(card, as: .good, now: now)

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.learningOverview(now: now)
            XCTAssertEqual(persisted.selectedDeck?.cardCount, 1)
            XCTAssertEqual(persisted.selectedDeck?.dueCount, 0)
            XCTAssertEqual(persisted.selectedDeck?.nextReview, due)
            let revisited = try await reopened.nextReview(in: deck.id, now: due)
            XCTAssertEqual(revisited?.word, card.word)
            XCTAssertEqual(revisited?.intervalSeconds, 86_400)
        }
    }

    func testDeckSelectionAndReviewHistoryAreIndependentAcrossDecksAndProfiles() async throws {
        try await withLibrary { directory, library in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let original = try await library.learningOverview(now: now)
            let general = try XCTUnwrap(original.selectedDeck)
            try await library.createLearningDeck("  English  ")
            let afterCreation = try await library.learningOverview(now: now)
            let english = try XCTUnwrap(afterCreation.selectedDeck)
            XCTAssertEqual(english.name, "English")
            XCTAssertEqual(afterCreation.decks.map(\.name), ["General", "English"])
            do {
                try await library.createLearningDeck("ｅｎｇｌｉｓｈ")
                XCTFail("Expected duplicate deck name to be rejected.")
            } catch LearningError.duplicateDeckName {}

            let definition = Definition(id: 1, term: "cedar", reading: "", text: "An evergreen tree.", dictionary: "Fixture")
            try await library.save(definition, to: general.id, now: now)
            try await library.save(definition, now: now)
            let destinations = try await library.savedDecks(for: [definition])
            XCTAssertEqual(destinations[definition.id], Set([general.id, english.id]))
            let next = try await library.nextReview(in: english.id, now: now)
            let card = try XCTUnwrap(next)
            let due = try await library.grade(card, as: .easy, now: now)
            XCTAssertEqual(due, now.addingTimeInterval(4 * 86_400))
            try await library.save(definition, to: english.id, now: now)
            do {
                _ = try await library.grade(card, as: .again, now: due)
                XCTFail("A stale card must not be graded twice.")
            } catch LearningError.reviewChanged {}

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.learningOverview(now: now)
            XCTAssertEqual(persisted.selectedDeckID, english.id)
            XCTAssertEqual(persisted.decks.map(\.cardCount), [1, 1])
            XCTAssertEqual(persisted.decks.map(\.dueCount), [1, 0])
            XCTAssertEqual(persisted.selectedDeck?.nextReview, due)
            let ready = try await reopened.nextReview(in: english.id, now: due)
            XCTAssertEqual(ready?.word, card.word)

            let separate = LocalLibrary(directory: directory, learningProfile: "japanese")
            let isolated = try await separate.learningOverview(now: now)
            XCTAssertEqual(isolated.decks.map(\.name), ["General"])
            XCTAssertEqual(isolated.selectedDeck?.cardCount, 0)
            let visible = try await separate.savedDecks(for: [definition])
            XCTAssertEqual(visible[definition.id], Set<Int64>())
            do {
                try await separate.selectLearningDeck(english.id)
                XCTFail("A different profile cannot select this deck.")
            } catch LearningError.unavailableDeck {}
        }
    }

    func testReviewRatingsSetDistinctIntervalsAndPriorIntervalAffectsScheduling() {
        XCTAssertEqual(ReviewRating.allCases.map { $0.interval(after: 0) }, [600, 21_600, 86_400, 345_600])
        XCTAssertEqual(ReviewRating.again.interval(after: 345_600), 600)
        XCTAssertEqual(ReviewRating.good.interval(after: 345_600), 691_200)
        XCTAssertEqual(ReviewRating.easy.interval(after: 365 * 86_400), 365 * 86_400)
    }

    func testVersionOneLibraryKeepsDefaultDictionariesAndScheduledCards() async throws {
        try await withLibrary { directory, library in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedVersionOneLibrary(at: directory.appending(path: "library.sqlite"))
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            let migrated = try await library.profiles()
            XCTAssertEqual(migrated.profiles.map(\.id), [LocalLibrary.defaultLearningProfile])
            XCTAssertEqual(migrated.active.name, "Default")
            let original = try await library.profileDictionaries()
            XCTAssertEqual(original.map(\.enabled), [true, true])
            let first = try await library.lookup(["cedar"])
            XCTAssertEqual(first.map(\.text), ["A cedar from First.", "A cedar from Second.", "A reading from First."])
            let learning = try await library.learningOverview(now: now)
            XCTAssertEqual(learning.selectedDeck?.name, "Previously selected")
            XCTAssertEqual(learning.selectedDeck?.cardCount, 1)
            XCTAssertEqual(learning.selectedDeck?.dueCount, 0)
            XCTAssertEqual(learning.selectedDeck?.nextReview, now.addingTimeInterval(3_600))

            try await library.moveDictionary(original[1].id, up: true)
            let reordered = try await library.lookup(["cedar"])
            XCTAssertEqual(reordered.map(\.text), ["A cedar from Second.", "A cedar from First.", "A reading from First."])
            try await library.setDictionary(original[1].id, enabled: false)
            let filtered = try await library.lookup(["cedar"])
            XCTAssertEqual(filtered.map(\.text), ["A cedar from First.", "A reading from First."])

            try await library.createProfile("  日本語  ")
            let created = try await library.profiles()
            XCTAssertEqual(created.active.name, "日本語")
            let japanese = LocalLibrary(directory: directory, learningProfile: created.active.id)
            let japaneseDictionaries = try await japanese.profileDictionaries()
            XCTAssertEqual(japaneseDictionaries.map(\.enabled), [false, false])
            let withoutDictionaries = try await japanese.lookup(["cedar"])
            XCTAssertTrue(withoutDictionaries.isEmpty)
            let independent = try await japanese.learningOverview(now: now)
            XCTAssertEqual(independent.selectedDeck?.name, "General")
            XCTAssertEqual(independent.selectedDeck?.cardCount, 0)
            let settings = SearchSettings(engine: .google, language: .japanese)
            try await japanese.setSearch(settings)
            try await japanese.setDictionary(original[1].id, enabled: true)
            let isolatedResults = try await japanese.lookup(["cedar"])
            XCTAssertEqual(isolatedResults.map(\.text), ["A cedar from Second."])

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.profiles()
            XCTAssertEqual(persisted.active.id, created.active.id)
            XCTAssertEqual(persisted.active.search, settings)
            try await reopened.selectProfile(migrated.active.id)
            let restored = try await reopened.profiles()
            XCTAssertEqual(restored.active.search, SearchSettings(engine: .google, language: .automatic))
            let priorities = try await reopened.profileDictionaries()
            XCTAssertEqual(priorities.map(\.id), [original[1].id, original[0].id])
            XCTAssertEqual(priorities.map(\.enabled), [false, true])
            let restoredLearning = try await reopened.learningOverview(now: now)
            XCTAssertEqual(restoredLearning.selectedDeck, learning.selectedDeck)
        }
    }

    func testNewImportEnablesOnlyImportingProfileAndReimportKeepsChoices() async throws {
        try await withLibrary { directory, library in
            try await library.createProfile("Island study")
            do {
                try await library.createProfile("ISLAND STUDY")
                XCTFail("Expected a duplicate profile name to be rejected.")
            } catch ProfileError.duplicateName {}
            let profiles = try await library.profiles()
            let island = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let archive = try fixture("TestDictionary")
            let imported = try await island.importArchive(at: archive)
            let enabled = try await island.profileDictionaries()
            let inactive = try await library.profileDictionaries()
            XCTAssertEqual(enabled, [ProfileDictionary(dictionary: imported, enabled: true)])
            XCTAssertEqual(inactive, [ProfileDictionary(dictionary: imported, enabled: false)])
            let reimported = try await library.importArchive(at: archive)
            XCTAssertEqual(reimported.id, imported.id)
            let unchanged = try await library.profileDictionaries()
            XCTAssertEqual(unchanged, inactive)
            let noDefinition = try await library.lookup(["cedar"])
            XCTAssertTrue(noDefinition.isEmpty)
            let definition = try await island.lookup(["cedar"])
            XCTAssertEqual(definition.first?.term, "cedar")
        }
    }

    func testVocabularyKnownRequiresSuccessfulMatureReviewInActiveProfile() async throws {
        try await withLibrary { directory, library in
            let term = Definition(id: 1, term: "cedar", reading: "", text: "Evergreen", dictionary: "Fixture")
            let start = Date(timeIntervalSince1970: 1_000_000)
            try await library.save(term, now: start)
            let overview = try await library.learningOverview(now: start)
            let deck = overview.selectedDeckID
            var clock = start
            let new = try await library.pageVocabulary()
            XCTAssertEqual(new.entries, [.init(term: "cedar", status: .unlearned)])

            for expected in [WordStudyStatus.learning, .known] {
                let next = try await library.nextReview(in: deck, now: clock)
                let card = try XCTUnwrap(next)
                clock = try await library.grade(card, as: .easy, now: clock)
                let vocabulary = try await library.pageVocabulary()
                XCTAssertEqual(vocabulary.entries, [.init(term: "cedar", status: expected)])
            }
            let next = try await library.nextReview(in: deck, now: clock)
            let mature = try XCTUnwrap(next)
            _ = try await library.grade(mature, as: .hard, now: clock)
            let afterHard = try await library.pageVocabulary()
            XCTAssertEqual(afterHard.entries, [.init(term: "cedar", status: .learning)])

            try await library.createProfile("Japanese")
            let profiles = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let otherVocabulary = try await other.pageVocabulary()
            XCTAssertTrue(otherVocabulary.entries.isEmpty)
        }
    }

    func testReadingListPersistsOriginalSnapshotAndKeepsProfilesSeparate() async throws {
        try await withLibrary { directory, library in
            let url = "https://example.invalid/reading?edition=2#term"
            let date = Date(timeIntervalSince1970: 12345)
            let coverage = try XCTUnwrap(PageCoverage(known: 3, total: 5, partial: true))
            try await library.savePage(url: url, title: "First title", coverage: coverage, now: date)
            try await library.savePage(url: url, title: "Changed", coverage: nil, now: date.addingTimeInterval(60))
            let reopened = LocalLibrary(directory: directory)
            let pages = try await reopened.readingList()
            let original = try XCTUnwrap(pages.first)
            XCTAssertEqual(pages.count, 1)
            XCTAssertEqual(original.title, "First title")
            XCTAssertEqual(original.savedAt, date)
            XCTAssertEqual(original.coverage, coverage)
            XCTAssertEqual(original.url.absoluteString, url)

            try await library.createProfile("French")
            let profiles = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let empty = try await other.readingList()
            XCTAssertTrue(empty.isEmpty)
            try await other.removePage(original.id)
            let stillSaved = try await reopened.readingList()
            XCTAssertEqual(stillSaved, pages)
            try await other.savePage(url: url, title: "", coverage: nil, now: date)
            let otherPages = try await other.readingList()
            XCTAssertEqual(otherPages.first?.title, "example.invalid")
            XCTAssertNil(otherPages.first?.coverage)
            try await reopened.removePage(original.id)
            let removed = try await reopened.readingList()
            XCTAssertTrue(removed.isEmpty)
        }
    }

    func testReadingListAddressesRequireExplicitHTTPWithoutCredentials() throws {
        XCTAssertEqual(try BrowserAddress.explicitPageURL("https://example.invalid/path?q=a%20b").host, "example.invalid")
        for invalid in ["look this up", "example.invalid", "//example.invalid", "https://user:pass@example.invalid",
                        "file:///private.html", "javascript:alert(1)", "https://example.invalid:99999",
                        "https://example.invalid/spaced path"] {
            XCTAssertThrowsError(try BrowserAddress.explicitPageURL(invalid), invalid)
        }
    }

    func testAddressFieldPreservesExplicitAndBareWebAddresses() throws {
        let search = SearchSettings(engine: .naver, language: .automatic)
        for (input, expected) in [
            (" http://example.invalid:8080/a?q=b#c ", "http://example.invalid:8080/a?q=b#c"),
            ("example.invalid/read?q=cedar#note", "https://example.invalid/read?q=cedar#note"),
            ("//example.invalid/path", "https://example.invalid/path"),
            ("[::1]:8080/read", "https://[::1]:8080/read"),
            ("localhost:8080/read", "https://localhost:8080/read"),
            ("intranet:8080/read", "https://intranet:8080/read"),
        ] {
            XCTAssertEqual(try BrowserAddress.resolve(input, search: search)?.absoluteString, expected, input)
        }
        XCTAssertNotNil(try BrowserAddress.resolve("https://例え.テスト/辞書", search: nil))
        XCTAssertNil(try BrowserAddress.resolve("   ", search: search))
        for invalid in ["file:///private/data", "javascript: alert(1)", "data:text/plain,hello", "https:",
                        "https:80", "https://", "https://user:pass@example.invalid", "/private/file", "foo\nbar"] {
            XCTAssertThrowsError(try BrowserAddress.resolve(invalid, search: search), invalid)
        }
        XCTAssertThrowsError(try BrowserAddress.resolve("cedar tree", search: nil))
    }

    func testKeywordSearchEncodesMultilingualTermsAndUsesProfileEngine() throws {
        let query = "辞書 + 바다 & می‌روم#"
        let examples: [(SearchSettings, String, String, String, String?)] = [
            (SearchSettings(engine: .google, language: .japanese), "www.google.com", "/search", "q", "lang_ja"),
            (SearchSettings(engine: .google, language: .simplifiedChinese), "www.google.com", "/search", "q", "lang_zh-CN"),
            (SearchSettings(engine: .naver, language: .japanese), "m.search.naver.com", "/search.naver", "query", nil),
            (SearchSettings(engine: .baidu, language: .automatic), "www.baidu.com", "/s", "wd", nil),
        ]
        for (search, host, path, parameter, language) in examples {
            let url = try XCTUnwrap(BrowserAddress.resolve(query, search: search))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertEqual(parts.host, host)
            XCTAssertEqual(parts.path, path)
            XCTAssertNil(parts.fragment)
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == parameter })?.value, query)
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == "lr" })?.value, language)
            XCTAssertEqual(parts.queryItems?.count, language == nil ? 1 : 2)
            XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
        }
    }

    private func seedLegacyLibrary(at url: URL) throws {
        try seedLibrary(at: url, sql: """
            CREATE TABLE saved(
                id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, text TEXT NOT NULL,
                dictionary TEXT NOT NULL, UNIQUE(term, reading, text, dictionary)
            );
            INSERT INTO saved VALUES (7, 'cedar', 'see-der', 'An evergreen tree.', 'Legacy Fixture');
            """)
    }

    private func seedVersionOneLibrary(at url: URL) throws {
        try seedLegacyLibrary(at: url)
        try seedLibrary(at: url, sql: """
            CREATE TABLE dictionaries(id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE, revision TEXT NOT NULL, count INTEGER NOT NULL);
            INSERT INTO dictionaries VALUES (7, 'First Fixture', '1', 2), (9, 'Second Fixture', '1', 1);
            CREATE TABLE definitions(
                id INTEGER PRIMARY KEY, dictionary_id INTEGER NOT NULL REFERENCES dictionaries(id) ON DELETE CASCADE,
                term TEXT NOT NULL, reading TEXT NOT NULL, term_key TEXT NOT NULL, reading_key TEXT NOT NULL,
                text TEXT NOT NULL, score REAL NOT NULL
            );
            INSERT INTO definitions VALUES
                (1, 7, 'cedar', '', 'cedar', '', 'A cedar from First.', 1),
                (2, 7, 'alder', 'cedar', 'alder', 'cedar', 'A reading from First.', 10),
                (3, 9, 'cedar', '', 'cedar', '', 'A cedar from Second.', 99);
            CREATE TABLE learning_decks(
                id INTEGER PRIMARY KEY, profile_key TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL,
                UNIQUE(profile_key, name_key)
            );
            CREATE TABLE learning_selection(
                profile_key TEXT PRIMARY KEY, deck_id INTEGER NOT NULL REFERENCES learning_decks(id)
            );
            CREATE TABLE learning_cards(
                deck_id INTEGER NOT NULL REFERENCES learning_decks(id) ON DELETE CASCADE,
                word_id INTEGER NOT NULL REFERENCES saved(id) ON DELETE CASCADE,
                due_at REAL NOT NULL, interval_seconds INTEGER NOT NULL DEFAULT 0,
                revision INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(deck_id, word_id)
            );
            INSERT INTO learning_decks VALUES (1, 'default', 'General', 'general'), (2, 'default', 'Previously selected', 'previously selected');
            INSERT INTO learning_selection VALUES ('default', 2);
            INSERT INTO learning_cards VALUES (2, 7, 1800003600, 86400, 3);
            PRAGMA user_version = 1;
            """)
    }

    private func seedLibrary(at url: URL, sql: String) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        let handle = try XCTUnwrap(database)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }
}
