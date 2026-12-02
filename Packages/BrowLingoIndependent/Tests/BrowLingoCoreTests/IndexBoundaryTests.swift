import Foundation
import XCTest
@testable import BrowLingoCore

final class IndexBoundaryTests: XCTestCase {
    private final class RecordingIndex: LookupIndex, @unchecked Sendable {
        let index: MemoryIndex
        private let lock = NSLock()
        private var calls: [[IndexKey]] = []

        init(_ index: MemoryIndex) { self.index = index }

        func lookup(_ keys: [IndexKey], rowLimit: Int) -> IndexBatch {
            lock.lock()
            calls.append(keys)
            lock.unlock()
            return index.lookup(keys, rowLimit: rowLimit)
        }

        func batches() -> [[IndexKey]] {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    func testUniqueBatchKeysAndStages() throws {
        let rules = try LanguageRules.bundled()
        let records = [
            DictionaryEntry(id: "ref", headword: "resounded", reference: .init("resound", explanation: "past")),
            DictionaryEntry(id: "head", headword: "resound", reading: "resound", partOfSpeech: .verb,
                            senses: [Sense("to sound again")], frequency: 12)
        ]
        let dictionary = LocalDictionary(id: "d", title: "Independent batch fixture",
                                         language: "en", entries: records)
        let recording = try RecordingIndex(MemoryIndex(dictionaries: [dictionary], rules: rules))
        let generations = Generations(dictionaries: 1, settings: 1)
        let engine = LookupEngine(generations: generations, rules: rules, index: recording)
        let result = try engine.lookup(.init(languages: ["en"], source: .field("resounded"),
                                             entryPoint: .field, generations: generations))
        XCTAssertEqual(result.candidates.count, 1)
        XCTAssertEqual(result.candidates.first?.evidence.map(\.kind), [.morphology, .reference])
        let batches = recording.batches()
        XCTAssertEqual(batches.count, 3)
        guard batches.count == 3 else { return }
        XCTAssertTrue(batches.allSatisfy { $0.count == Set($0).count })
        XCTAssertEqual(Set(batches[0].map(\.lane)), [.surface, .reading, .gloss])
        XCTAssertEqual(batches[1].map(\.lane), [.referenceTarget])
        XCTAssertEqual(batches[2].map(\.lane), [.metadata])
    }

    func testSurfaceProbesReachLaterLanguagesWhenAnUnspacedPassageSaturatesTheBudget() throws {
        let rules = try LanguageRules.bundled()
        let entry = DictionaryEntry(id: "sample", headword: "玻璃杯", senses: [Sense("last language fixture")])
        let dictionary = LocalDictionary(id: "last", title: "Synthetic", language: "th", entries: [entry])
        let generations = Generations(dictionaries: 1, settings: 1)
        let engine = try LookupEngine(generations: generations, rules: rules, dictionaries: [dictionary])
        let prefix = String(repeating: "物", count: 72)
        let original = prefix + "玻璃杯" + prefix
        let source = SourceText(documentID: "doc", revision: 1, unitID: "p", kind: .web, original: original)
        let result = try engine.lookup(.init(languages: ["zh", "ja", "yue", "lo", "km", "th"],
            source: source, entryPoint: .tap(originalUTF16: 73), generations: generations))
        XCTAssertEqual(result.candidates.first?.language, "th")
        XCTAssertEqual(result.candidates.first?.range.original, TextSpan(72, 75))
        XCTAssertTrue(result.isTruncated)
    }
}
