import Foundation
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
            let words = try await reopened.words()
            let dictionary = try await reopened.dictionaries()
            XCTAssertEqual(words.count, 1)
            XCTAssertEqual(words.first?.term, "cedar")
            XCTAssertEqual(words.first?.text, definition.text)
            XCTAssertEqual(dictionary.first?.count, 3)
        }
    }
}
