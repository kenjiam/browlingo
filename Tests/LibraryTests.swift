import Foundation
import SQLite3
import XCTest
@testable import Browlingo

final class LibraryTests: XCTestCase {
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

    private func seedLegacyLibrary(at url: URL) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        let handle = try XCTUnwrap(database)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, """
            CREATE TABLE saved(
                id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, text TEXT NOT NULL,
                dictionary TEXT NOT NULL, UNIQUE(term, reading, text, dictionary)
            );
            INSERT INTO saved VALUES (7, 'cedar', 'see-der', 'An evergreen tree.', 'Legacy Fixture');
            """, nil, nil, nil), SQLITE_OK)
    }
}
