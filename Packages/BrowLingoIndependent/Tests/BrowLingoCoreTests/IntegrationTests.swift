import Foundation
import XCTest
@testable import BrowLingoCore

final class IntegrationTests: XCTestCase {
    private func reader(_ text: String, kind: DocumentKind,
                        generations: Generations, unit: String = "unit") -> LookupRequest {
        let source = SourceText(documentID: "document", revision: 3, unitID: unit,
                                kind: kind, original: text)
        return .init(languages: ["en"], source: source, entryPoint: .tap(originalUTF16: 3),
                     generations: generations)
    }

    private func archive(_ gloss: String) throws -> Data {
        let entry = DictionaryEntry(id: "lamp", headword: "lamp", reading: "lamp",
            partOfSpeech: .noun, senses: [Sense(gloss, tags: ["test"], attachmentIDs: ["lamp-audio"])])
        let dictionary = LocalDictionary(id: "samples", title: "Synthetic samples",
                                         language: "en", entries: [entry])
        return try JSONEncoder().encode(DictionaryArchive(dictionary: dictionary))
    }

    private func field(_ engine: LookupEngine, term: String = "lamp") throws -> LookupResult {
        try engine.lookup(.init(languages: ["en"], source: .field(term), entryPoint: .field,
                                generations: engine.generations))
    }

    func testSourceContractsShareTheSameLookup() async throws {
        let store = try LocalDictionaryStore(rules: .bundled())
        let receipt = try await store.importDictionary(archive("a light fixture"))
        let engine = await store.snapshot()
        let typed = try field(engine)
        for kind in [DocumentKind.web, .pdfText, .pdfOCR, .epub, .imageOCR, .subtitles] {
            let result = try engine.lookup(reader("A lamp glows.", kind: kind,
                                                  generations: receipt.generations))
            XCTAssertEqual(result.candidates.first?.sense, typed.candidates.first?.sense, kind.rawValue)
            XCTAssertEqual(result.candidates.first?.range.segments, [TextSpan(2, 6)], kind.rawValue)
            XCTAssertEqual(result.context?.visible, "A lamp glows.")
            let quote = try XCTUnwrap(StudyQuote(result: result, rank: 1))
            XCTAssertEqual(quote.unitID, "unit")
            XCTAssertEqual(quote.documentRevision, 3)
        }
    }

    func testPersistentImportRejectsFailuresAndKeepsStudyRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        let studyURL = directory.appendingPathComponent("study.json")
        let studyData = Data("{\"quote\":\"an independent record\"}".utf8)
        try studyData.write(to: studyURL)
        let store = try LocalDictionaryStore(rules: .bundled(), storageURL: stateURL)
        let payload = try archive("first meaning")
        let initial = try await store.importDictionary(payload)
        XCTAssertTrue(initial.didChange)
        XCTAssertEqual(initial.missingAttachmentIDs, ["lamp-audio"])
        let initialEngine = await store.snapshot()
        XCTAssertEqual(try field(initialEngine).candidates.first?.sense.gloss, "first meaning")
        let beforeFailure = try Data(contentsOf: stateURL)
        for (data, expected) in [
            (Data("PK archive".utf8), DictionaryImportError.unsupportedFormat),
            (Data("{\"schemaVersion\":99}".utf8), .unsupportedVersion(99)),
            (Data("{\"schemaVersion\":2,".utf8), .corruptJSON)
        ] {
            do {
                _ = try await store.importDictionary(data)
                XCTFail("bad update was accepted")
            } catch let error as DictionaryImportError {
                XCTAssertEqual(error, expected)
            }
            let afterFailure = await store.snapshot()
            XCTAssertEqual(try field(afterFailure).candidates.first?.sense.gloss, "first meaning")
            XCTAssertEqual(afterFailure.generations, initial.generations)
            XCTAssertEqual(try Data(contentsOf: stateURL), beforeFailure)
        }

        // Make atomic replacement fail without modifying the store actor's current state.
        let backup = directory.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: stateURL, to: backup)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: false)
        do {
            _ = try await store.importDictionary(archive("next meaning"))
            XCTFail("update was expected to fail to persist")
        } catch {
            let afterFailure = await store.snapshot()
            XCTAssertEqual(afterFailure.generations, initial.generations)
            XCTAssertEqual(try field(afterFailure).candidates.first?.sense.gloss, "first meaning")
        }
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.moveItem(at: backup, to: stateURL)
        XCTAssertEqual(try Data(contentsOf: stateURL), beforeFailure)
        let unchanged = try await store.importDictionary(payload)
        XCTAssertFalse(unchanged.didChange)
        XCTAssertEqual(unchanged.generations, initial.generations)
        let updatePayload = try archive("next meaning")
        let updated = try await store.importDictionary(updatePayload, availableAttachmentIDs: ["lamp-audio"])
        XCTAssertEqual(updated.missingAttachmentIDs, [])
        XCTAssertGreaterThan(updated.generations.dictionaries, initial.generations.dictionaries)
        let reopened = try LocalDictionaryStore(rules: .bundled(), storageURL: stateURL)
        let reopenedEngine = await reopened.snapshot()
        XCTAssertEqual(reopenedEngine.generations, updated.generations)
        XCTAssertEqual(try field(reopenedEngine).candidates.map { $0.sense.gloss }, ["next meaning"])
        XCTAssertEqual(try Data(contentsOf: studyURL), studyData)
    }

    func testLegacyImportRetainsReadingGlossPOSAndDisabledStateAcrossUpdate() async throws {
        let payload = Data("""
        {"schemaVersion":1,"id":"legacy","title":"Legacy synthetic fixture","language":"en",
         "entries":[{"id":"plan","word":"plan","reading":"plan-reading","pos":"verb",
                      "definitions":["make arrangements"]}]}
        """.utf8)
        let store = try LocalDictionaryStore(rules: .bundled())
        _ = try await store.importDictionary(payload)
        let initial = await store.snapshot()
        let results = try field(initial, term: "planning")
        XCTAssertEqual(results.candidates.first?.reading, "plan-reading")
        XCTAssertEqual(results.candidates.first?.partOfSpeech, .verb)
        XCTAssertEqual(results.candidates.first?.sense.gloss, "make arrangements")
        _ = try await store.setEnabled(false, dictionaryID: "legacy")
        _ = try await store.importDictionary(Data(String(decoding: payload, as: UTF8.self)
            .replacingOccurrences(of: "make arrangements", with: "arrange").utf8))
        let disabled = await store.snapshot()
        XCTAssertTrue(try field(disabled, term: "planning").candidates.isEmpty)
        _ = try await store.setEnabled(true, dictionaryID: "legacy")
        let enabled = await store.snapshot()
        XCTAssertEqual(try field(enabled, term: "planning").candidates.first?.sense.gloss, "arrange")
    }

    func testConcurrentLookupAndGenerationInvalidation() async throws {
        let store = try LocalDictionaryStore(rules: .bundled())
        let initial = try await store.importDictionary(archive("old"))
        let first = await store.snapshot()
        let originalRequest = reader("A lamp glows.", kind: .web, generations: initial.generations)
        try await withThrowingTaskGroup(of: Int.self) { tasks in
            for _ in 0..<24 {
                tasks.addTask { try (0..<12).map { _ in
                    try first.lookup(originalRequest).candidates.count
                }.reduce(0, +) }
            }
            _ = try await store.setEnabled(false, dictionaryID: "samples")
            let next = await store.snapshot()
            XCTAssertThrowsError(try next.lookup(originalRequest)) {
                XCTAssertEqual($0 as? LookupError, .staleGeneration)
            }
            let newRequest = self.reader("A lamp glows.", kind: .web, generations: next.generations)
            XCTAssertTrue(try next.lookup(newRequest).candidates.isEmpty)
            var expected = 0
            for try await completed in tasks { expected += completed }
            XCTAssertEqual(expected, 288)
        }
        let afterSettings = try await store.updateSettings(.init(enforcePartOfSpeech: false, candidateLimit: 5))
        XCTAssertEqual(afterSettings.settings, initial.generations.settings + 1)
    }

    @MainActor
    func testLatestRequestAndDocumentRevisionControlPresentation() async throws {
        let store = try LocalDictionaryStore(rules: .bundled())
        let receipt = try await store.importDictionary(archive("lamp"))
        let engine = await store.snapshot()
        let earlier = reader("A lamp glows.", kind: .subtitles, generations: receipt.generations,
                             unit: "earlier-cue")
        let latest = reader("A lamp dims.", kind: .subtitles, generations: receipt.generations,
                            unit: "current-cue")
        let gate = LookupPresentationGate()
        let oldTicket = gate.begin(earlier)
        let currentTicket = gate.begin(latest)
        let oldResult = try engine.lookup(earlier)
        let currentResult = try engine.lookup(latest)
        XCTAssertFalse(gate.present(oldResult, for: oldTicket) { _ in XCTFail("old ticket was accepted") })
        XCTAssertFalse(gate.present(oldResult, for: currentTicket) { _ in XCTFail("wrong cue was accepted") })
        XCTAssertTrue(gate.present(currentResult, for: currentTicket) { result in
            XCTAssertEqual(result.unitID, "current-cue")
        })
        XCTAssertFalse(gate.present(currentResult, for: currentTicket) { _ in XCTFail("ticket replay") })
        let sameSource = LookupRequest(languages: latest.languages, source: latest.source,
                                       entryPoint: latest.entryPoint, generations: latest.generations)
        let sameSourceTicket = gate.begin(sameSource)
        XCTAssertFalse(gate.present(currentResult, for: sameSourceTicket) { _ in
            XCTFail("old request shares the source and generations")
        })
        XCTAssertTrue(gate.present(try engine.lookup(sameSource), for: sameSourceTicket) { _ in })
        let pending = gate.begin(latest)
        gate.invalidate()
        XCTAssertFalse(gate.present(currentResult, for: pending) { _ in XCTFail("invalidated result") })
    }
}
