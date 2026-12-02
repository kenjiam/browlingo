import Foundation
import XCTest
@testable import BrowLingoCore

final class LookupTests: XCTestCase {
    private let generation = Generations(dictionaries: 7, settings: 3)

    private func dictionary(_ language: String, _ entries: [DictionaryEntry],
                            id: String? = nil, priority: Int = 0) -> LocalDictionary {
        let id = id ?? language
        return LocalDictionary(id: id, title: "Synthetic " + id, language: language,
                               priority: priority, entries: entries)
    }

    private func entry(_ text: String, _ part: PartOfSpeech? = nil, id: String? = nil,
                       reading: String? = nil, gloss: String? = nil,
                       aliases: [String] = []) -> DictionaryEntry {
        DictionaryEntry(id: id ?? text, headword: text, reading: reading, aliases: aliases,
                        partOfSpeech: part, senses: [Sense(gloss ?? "meaning of " + text)])
    }

    private func engine(_ dictionaries: [LocalDictionary], pos: Bool = true,
                        limit: Int = 24) throws -> LookupEngine {
        try LookupEngine(generations: generation, settings: .init(enforcePartOfSpeech: pos,
                                                                  candidateLimit: limit),
                         rules: .bundled(), dictionaries: dictionaries)
    }

    private func field(_ term: String, _ language: String,
                       reading: String? = nil) -> LookupRequest {
        LookupRequest(languages: [language], source: .field(term), entryPoint: .field,
                      generations: generation, requestedReading: reading)
    }

    private func tap(_ text: String, _ offset: Int, _ language: String,
                     reading: String? = nil) -> LookupRequest {
        LookupRequest(languages: [language], source: SourceText(documentID: "page", revision: 2,
            unitID: "p1", kind: .web, original: text), entryPoint: .tap(originalUTF16: offset),
            generations: generation, requestedReading: reading)
    }

    func testReaderTapAndSearchFieldAndSentence() throws {
        let lookup = try engine([dictionary("en", [entry("lantern", .noun)])])
        let read = try lookup.lookup(tap("The lantern tilted. A bell rang.", 7, "en"))
        let typed = try lookup.lookup(field("lantern", "en"))
        XCTAssertEqual(read.candidates.map(\.headword), ["lantern"])
        XCTAssertEqual(read.candidates.map(\.headword), typed.candidates.map(\.headword))
        XCTAssertEqual(read.candidates.map(\.sense), typed.candidates.map(\.sense))
        XCTAssertEqual(read.candidates[0].range.original, TextSpan(4, 11))
        XCTAssertEqual(read.context?.visible, "The lantern tilted.")
        XCTAssertEqual(StudyQuote(result: read, rank: 1)?.match.visible, "lantern")
        XCTAssertEqual(try lookup.lookup(field("meaning of lantern", "en")).candidates.first?.evidence
            .first?.kind, .gloss)
        XCTAssertTrue(try lookup.lookup(field("a different word", "en")).candidates.isEmpty)
    }

    func testChineseLongestAndWordLevelAliasesAndPinyin() throws {
        let lookup = try engine([dictionary("zh", [
            entry("玻璃杯", .noun), entry("玻璃", .noun),
            entry("图书馆", .noun, id: "t1", reading: "Tú Shū Guǎn", gloss: "library",
                  aliases: ["圖書館"]),
            entry("图书馆", .noun, id: "t2", reading: "túshūguǎn", gloss: "library"),
            entry("頭髮", gloss: "hair"), entry("發展", gloss: "develop")
        ])])
        let glass = try lookup.lookup(tap("玻璃杯摔碎了", 0, "zh"))
        XCTAssertEqual(glass.candidates.map(\.headword), ["玻璃杯", "玻璃"])
        XCTAssertEqual(glass.candidates.map { $0.range.original }, [TextSpan(0, 3), TextSpan(0, 2)])
        let center = try lookup.lookup(tap(String(repeating: "物", count: 72) + "玻璃杯"
            + String(repeating: "物", count: 72), 73, "zh"))
        XCTAssertEqual(center.candidates.first?.headword, "玻璃杯")
        XCTAssertEqual(center.candidates.first?.range.original, TextSpan(72, 75))
        XCTAssertTrue(center.isTruncated)
        let traditional = try lookup.lookup(field("圖書館", "zh"))
        XCTAssertEqual(traditional.candidates.map(\.headword), ["图书馆"])
        XCTAssertEqual(traditional.candidates.first?.range.visible, "圖書館")
        XCTAssertEqual(traditional.candidates.first?.evidence.first?.kind, .alias)
        let simple = try lookup.lookup(field("图书馆", "zh"))
        XCTAssertEqual(simple.candidates.count, 1)
        XCTAssertEqual(simple.candidates.first?.equivalentSources.map(\.entryID), ["t2"])
        XCTAssertEqual(try lookup.lookup(field("tú shū guǎn", "zh")).candidates.first?.sense.gloss,
                       "library")
        XCTAssertEqual(try lookup.lookup(field("頭髮", "zh")).candidates.first?.sense.gloss, "hair")
        XCTAssertEqual(try lookup.lookup(field("發展", "zh")).candidates.first?.sense.gloss, "develop")
        XCTAssertTrue(try lookup.lookup(field("頭發", "zh")).candidates.isEmpty)

        let unpaired = try engine([dictionary("zh", [entry("图书馆")])])
        XCTAssertTrue(try unpaired.lookup(field("圖書館", "zh")).candidates.isEmpty)
    }

    func testEnglishPossessivesContractionsAndIrregular() throws {
        let lookup = try engine([dictionary("en", [
            entry("become", .verb), entry("world", .noun, gloss: "the planet or its inhabitants"),
            entry("world", .verb, id: "world-verb"), entry("violin", .noun),
            entry("she had"), entry("she would"), entry("plan", .verb),
            entry("polish", .verb), entry("polish", .noun, id: "polish-noun")
        ])])
        XCTAssertEqual(try lookup.lookup(field("became", "en")).candidates.map(\.headword), ["become"])
        XCTAssertEqual(try lookup.lookup(field("planning", "en")).candidates.map(\.headword), ["plan"])
        for text in ["world's", "world’s", "violin's", "violin’s"] {
            let result = try lookup.lookup(field(text, "en"))
            XCTAssertEqual(result.candidates.count, 1)
            XCTAssertEqual(result.candidates.first?.range.visible, text)
            XCTAssertEqual(result.candidates.first?.partOfSpeech, .noun)
        }
        for text in ["she’d", "she'd"] {
            let result = try lookup.lookup(field(text, "en"))
            XCTAssertEqual(Set(result.candidates.map(\.headword)), ["she had", "she would"])
            XCTAssertTrue(result.candidates.allSatisfy { $0.range.visible == text })
        }
        for text in ["don’t polish", "don't polish"] {
            let result = try lookup.lookup(field(text, "en"))
            XCTAssertEqual(result.candidates.count, 1)
            XCTAssertEqual(result.candidates.first?.headword, "polish")
            XCTAssertEqual(result.candidates.first?.partOfSpeech, .verb)
            XCTAssertEqual(result.candidates.first?.range.visible, text)
        }
    }

    func testEnglishPhrasesGapsAndCompleteHyphenatedWords() throws {
        let lookup = try engine([dictionary("en", [
            entry("spill the beans", .verb), entry("spill", .verb), entry("oil-lamp"),
            entry("oil-lam"), entry("hand back", .verb), entry("take over", .verb),
            entry("hand", .verb), entry("notebook", .noun)
        ])])
        let examples = [
            ("spilled the beans", "spill the beans"),
            ("handed notebook back", "hand back"),
            ("handed the notebook back", "hand back"),
            ("handed my old red bag back", "hand back"),
            ("took the project over", "take over")
        ]
        for (text, headword) in examples {
            let read = try lookup.lookup(tap(text, 2, "en"))
            XCTAssertEqual(read.candidates.first?.headword, headword, text)
            XCTAssertEqual(read.candidates.first?.range.visible, text, text)
            XCTAssertEqual(try lookup.lookup(field(text, "en")).candidates.first?.headword, headword)
        }
        let single = try lookup.lookup(tap("She spilled the beans.", 6, "en"))
        XCTAssertEqual(single.candidates.map(\.headword), ["spill the beans", "spill"])
        let split = try lookup.lookup(tap("handed, the notebook back", 1, "en"))
        XCTAssertFalse(split.candidates.contains { $0.headword == "hand back" })
        XCTAssertTrue(try lookup.lookup(field("handed, the notebook back", "en")).candidates.isEmpty)
        XCTAssertFalse(try lookup.lookup(tap("handed my big old red bag back", 1, "en"))
            .candidates.contains { $0.headword == "hand back" })
        let quoted = try lookup.lookup(tap("“oil-lamp”", 5, "en"))
        XCTAssertEqual(quoted.candidates.map(\.headword), ["oil-lamp"])
        XCTAssertEqual(quoted.candidates.first?.range.original, TextSpan(1, 9))
        XCTAssertEqual(try lookup.lookup(field("“oil-lamp”", "en")).candidates.map(\.headword),
                       ["oil-lamp"])
    }

    func testJapaneseKoreanAndOriginalNormalization() throws {
        let lookup = try engine([
            dictionary("ja", [entry("泳ぐ", .verb), entry("眺める", .verb, reading: "ながめる"),
                              entry("カヌー"), entry("ガラス"), entry("橋", reading: "はし"),
                              entry("箸", reading: "はし")]),
            dictionary("ko", [entry("도와주다", .verb), entry("걷다", .verb)])
        ])
        let swim = try lookup.lookup(field("泳がなかった", "ja"))
        XCTAssertEqual(swim.candidates.first?.headword, "泳ぐ")
        XCTAssertEqual(swim.candidates.first?.evidence.first?.steps.count, 2)
        let reader = try lookup.lookup(tap("海を眺めていた。", 2, "ja"))
        XCTAssertEqual(reader.candidates.first?.headword, "眺める")
        XCTAssertEqual(reader.candidates.first?.range.visible, "眺めていた")
        XCTAssertEqual(reader.candidates.first?.range.original, TextSpan(2, 7))
        let fieldLemmatized = try lookup.lookup(field("眺めていた", "ja"))
        XCTAssertEqual(fieldLemmatized.candidates.first?.sense, reader.candidates.first?.sense)
        for (text, language, headword) in [
            ("ｶﾇｰ", "ja", "カヌー"), ("かぬー", "ja", "カヌー"),
            ("カ\u{3099}ラス", "ja", "ガラス"), ("도와줬어요", "ko", "도와주다"),
            ("걸었어요", "ko", "걷다"),
            ("걸었어요".decomposedStringWithCanonicalMapping, "ko", "걷다")
        ] {
            let match = try XCTUnwrap(lookup.lookup(field(text, language)).candidates.first, text)
            XCTAssertEqual(match.headword, headword)
            XCTAssertEqual(Array(match.range.visible.utf16), Array(text.utf16))
            XCTAssertEqual(match.range.original, TextSpan(0, text.utf16.count))
        }
        XCTAssertEqual(Set(try lookup.lookup(field("はし", "ja")).candidates.map(\.headword)),
                       ["橋", "箸"])
        let koRead = try lookup.lookup(tap("오늘 걸었어요. 내일", 4, "ko"))
        XCTAssertEqual(koRead.candidates.first?.range.original, TextSpan(3, 7))
        XCTAssertEqual(koRead.candidates.first?.sense,
                       try lookup.lookup(field("걸었어요", "ko")).candidates.first?.sense)
    }

    func testVisibleProjectionCombiningAndSupplementary() throws {
        let lookup = try engine([dictionary("ja", [entry("泳ぐ", .verb)]),
                                 dictionary("es", [entry("té")]),
                                 dictionary("zh", [entry("𠀀字")])])
        let ruby = SourceText(documentID: "epub", revision: 5, unitID: "p", kind: .epub,
                              original: "😀泳およがなかった。", visibleRuns: [TextSpan(0, 3), TextSpan(5, 11)])
        let read = try lookup.lookup(LookupRequest(languages: ["ja"], source: ruby,
            entryPoint: .tap(originalUTF16: 2), generations: generation))
        let result = try XCTUnwrap(read.candidates.first)
        XCTAssertEqual(result.range.visible, "泳がなかった")
        XCTAssertEqual(result.range.original, TextSpan(2, 10))
        XCTAssertEqual(result.range.segments, [TextSpan(2, 3), TextSpan(5, 10)])
        XCTAssertEqual(read.context?.visible, "😀泳がなかった。")
        let selected = try lookup.lookup(.init(languages: ["ja"], source: ruby,
            entryPoint: .selection(original: TextSpan(2, 10)), generations: generation))
        XCTAssertEqual(selected.candidates.first?.range, result.range)

        let mark = "🙂te\u{0301} 🙂"
        let accent = try lookup.lookup(tap(mark, 3, "es"))
        XCTAssertEqual(accent.candidates.first?.range.original, TextSpan(2, 5))
        XCTAssertEqual(accent.candidates.first?.range.visible.utf16.count, 3)
        let supplementary = try lookup.lookup(tap("🙂𠀀字🙂", 2, "zh"))
        XCTAssertEqual(supplementary.candidates.first?.range.original, TextSpan(2, 5))
        XCTAssertThrowsError(try lookup.lookup(tap("🙂𠀀字🙂", 3, "zh"))) {
            XCTAssertEqual($0 as? LookupError, .invalidAnchor)
        }
    }

    func testRankingReadingsAndSourceDistinctions() throws {
        let lookup = try engine([
            dictionary("ja", [entry("しるし", .noun, reading: "しるし"),
                              entry("しるしを付ける", .verb, reading: "しるしをつける")], id: "low", priority: 9),
            dictionary("ja", [entry("しるし", .noun, reading: "しるし"),
                              entry("しるし", .noun, id: "dialect", reading: "しーるし")],
                              id: "high", priority: 1)
        ])
        let text = "しるしを付けるとあとで見つかる。"
        let ordinary = try lookup.lookup(tap(text, 0, "ja"))
        XCTAssertEqual(ordinary.candidates.first?.range.visible, "しるしを付ける")
        let requested = try lookup.lookup(tap(text, 0, "ja", reading: "しるし"))
        XCTAssertEqual(requested.candidates.first?.source.dictionaryID, "high")
        XCTAssertEqual(requested.candidates.first?.range.original, TextSpan(0, 3))
        XCTAssertEqual(requested.candidates.filter {
            $0.headword == "しるし" && $0.reading == "しるし"
        }.map { $0.source.dictionaryID }, ["high", "low"])
        XCTAssertEqual(Set(requested.candidates.filter { $0.headword == "しるし" }.compactMap(\.reading)),
                       ["しるし", "しーるし"])
        XCTAssertEqual(requested.candidates.first { $0.headword == "しるしを付ける" }?.range.original,
                       TextSpan(0, 7))
        let secondPass = try lookup.lookup(tap(text, 0, "ja", reading: "しるし"))
        XCTAssertEqual(requested.candidates, secondPass.candidates)
    }

    func testDirectPriorityPOSReferencesAndMetadata() throws {
        let references = [
            DictionaryEntry(id: "went", headword: "went",
                            reference: DictionaryReference("go", explanation: "past tense",
                                                           partOfSpeech: .verb)),
            DictionaryEntry(id: "lost-ref", headword: "lost-ref",
                            reference: DictionaryReference("absent", explanation: "test missing target")),
            DictionaryEntry(id: "cy-a", headword: "cy-a",
                            reference: DictionaryReference("cy-b", explanation: "test cycle")),
            DictionaryEntry(id: "cy-b", headword: "cy-b",
                            reference: DictionaryReference("cy-a", explanation: "test cycle"))
        ]
        let dictionaries = [
            dictionary("en", [entry("walk", .verb), entry("walk", .noun, id: "walk-noun"),
                              entry("go", .verb)] + references, id: "preferred", priority: 0),
            dictionary("en", [entry("walked", .noun)], id: "other", priority: 9),
            dictionary("en", [DictionaryEntry(id: "frequency", headword: "go", frequency: 81,
                                              pronunciation: "test pronunciation"),
                              DictionaryEntry(id: "only-meta", headword: "frequency-only", frequency: 2)],
                       id: "annotations")
        ]
        let checked = try engine(dictionaries)
        let walked = try checked.lookup(field("walked", "en"))
        XCTAssertEqual(walked.candidates.map(\.headword), ["walked", "walk"])
        XCTAssertEqual(walked.candidates.first?.evidence.first?.kind, .direct)
        XCTAssertEqual(walked.candidates.last?.partOfSpeech, .verb)
        let relaxed = try engine(dictionaries, pos: false)
        XCTAssertEqual(try relaxed.lookup(field("walked", "en")).candidates.count, 3)
        let went = try checked.lookup(field("went", "en"))
        XCTAssertEqual(went.candidates.count, 1)
        XCTAssertTrue(went.candidates.first?.evidence.contains(where: {
            $0.kind == .reference && $0.steps.contains("dictionary-reference: past tense")
        }) ?? false)
        XCTAssertEqual(went.candidates.first?.metadata.first?.frequency, 81)
        XCTAssertTrue(try checked.lookup(field("frequency-only", "en")).candidates.isEmpty)
        XCTAssertTrue(try checked.lookup(field("lost-ref", "en")).candidates.isEmpty)
        XCTAssertTrue(try checked.lookup(field("cy-a", "en")).candidates.isEmpty)
    }

    func testBudgetsAndMalformedSource() throws {
        let numerous = (0..<170).map { entry("echo", id: "row-\($0)", gloss: "synthetic \($0)") }
        let lookup = try engine([dictionary("en", numerous)], limit: 10)
        let bounded = try lookup.lookup(field("echo", "en"))
        XCTAssertEqual(bounded.candidates.count, 10)
        XCTAssertTrue(bounded.isTruncated)
        XCTAssertThrowsError(try lookup.lookup(field(String(repeating: "x", count: 40_000), "en"))) {
            XCTAssertEqual($0 as? LookupError, .sourceTooLarge)
        }
        let validSize = try lookup.lookup(tap(String(repeating: "x", count: 900), 6, "en"))
        XCTAssertTrue(validSize.isTruncated)
        XCTAssertTrue(validSize.candidates.isEmpty)
        let malformed = SourceText(documentID: "x", revision: 1, unitID: "x", kind: .web,
                                   original: "🙂echo", visibleRuns: [TextSpan(1, Int.max)])
        XCTAssertThrowsError(try lookup.lookup(.init(languages: ["en"], source: malformed,
            entryPoint: .tap(originalUTF16: 2), generations: generation))) {
            XCTAssertEqual($0 as? LookupError, .invalidProjection)
        }
        XCTAssertThrowsError(try lookup.lookup(.init(languages: ["en"], source: .field("echo"),
            entryPoint: .field, generations: .init(dictionaries: 6, settings: 3)))) {
            XCTAssertEqual($0 as? LookupError, .staleGeneration)
        }
    }
}
