import Foundation
import XCTest
@testable import BrowLingoCore

final class JapaneseVoiceTests: XCTestCase {
    private static let generations = Generations(dictionaries: 1, settings: 1)

    private struct FixtureIndex: LookupIndex {
        let rows: [String: [IndexRow]]

        func lookup(_ keys: [IndexKey], rowLimit: Int) -> IndexBatch {
            IndexBatch(rows: Dictionary(uniqueKeysWithValues: keys.compactMap { key in
                guard key.lane == .surface, let matches = rows[key.term] else { return nil }
                return (key, Array(matches.prefix(rowLimit)))
            }))
        }
    }

    private var checkoutRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func revisionOneRules() throws -> LanguageRules {
        let root = checkoutRoot.appendingPathComponent("IndependentLanguagePacks")
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("ja-r1-") })
        return try LanguageRules(data: Data(contentsOf: file), onlyLanguage: "ja")
    }

    private func rehearsalData(_ overrides: [String: [String: String]] = [:],
                               languages: [String] = ["ja"]) throws -> Data {
        let fixture = checkoutRoot.appendingPathComponent("TestFixtures/TestJapaneseVoicePack.json")
        let data = try Data(contentsOf: fixture)
        guard !overrides.isEmpty || languages != ["ja"] else { return data }
        // Change only the test inputs needed by this case. These profiles stay in memory.
        var pack = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var profiles = try XCTUnwrap(pack["profiles"] as? [[String: Any]])
        var voice = try XCTUnwrap(profiles.first?["verbVoice"] as? [String: Any])
        for (field, values) in overrides { voice[field] = values }
        profiles[0]["languages"] = languages
        profiles[0]["verbVoice"] = voice
        pack["profiles"] = profiles
        return try JSONSerialization.data(withJSONObject: pack)
    }

    private func rehearsalRules(_ overrides: [String: [String: String]] = [:]) throws -> LanguageRules {
        try LanguageRules(data: rehearsalData(overrides), onlyLanguage: "ja")
    }

    private func row(_ id: String, _ lemma: String, reading: String? = nil, senses: [String]? = nil,
                     part: PartOfSpeech? = nil, classes: Set<JapaneseVerbClass> = [], uncertain: Bool = false,
                     dictionary: String = "primary", priority: Int = 0) -> IndexRow {
        let structure = part.map {
            StructuredPartOfSpeech(parts: [$0], hasUnrecognizedLabels: uncertain, japaneseVerbClasses: classes)
        }
        let entry = DictionaryEntry(id: id, headword: lemma, reading: reading, partOfSpeech: part,
                                    senses: (senses ?? [id]).map { Sense($0) })
        return IndexRow(dictionaryID: dictionary, title: dictionary, priority: priority, kind: .direct,
                        entry: entry, structuredPartOfSpeech: structure)
    }

    private func engine(_ records: [IndexRow], using suppliedRules: LanguageRules? = nil) throws -> LookupEngine {
        let rules = try suppliedRules ?? rehearsalRules()
        let index = FixtureIndex(rows: Dictionary(grouping: records) {
            rules.indexKey($0.entry.headword, language: "ja", lane: .surface)
        })
        return LookupEngine(generations: Self.generations, rules: rules, index: index)
    }

    private func field(_ text: String) -> LookupRequest {
        LookupRequest(languages: ["ja"], source: .field(text), entryPoint: .field, generations: Self.generations)
    }

    private func tap(_ text: String, at offset: Int) -> LookupRequest {
        LookupRequest(languages: ["ja"],
            source: SourceText(documentID: "voice", revision: 1, unitID: "p", kind: .web, original: text),
            entryPoint: .tap(originalUTF16: offset), generations: Self.generations)
    }

    func testBothVoicesAndAllEndingsThroughReaderTap() throws {
        let records = [
            row("ichidan", "閉じる", part: .verb, classes: [.ichidan]),
            row("godan", "刻む", part: .verb, classes: [.godan])
        ]
        let bases = [("閉じられ", "閉じる", "tap-passive"), ("閉じさせ", "閉じる", "tap-causative"),
                     ("刻まれ", "刻む", "tap-passive"), ("刻ませ", "刻む", "tap-causative")]
        for suffix in ["ます", "ました", "ません", "ませんでした", "なかった"] {
            let rules = try rehearsalRules([
                "endings": [suffix: "tap-ending"],
                "ichidanMarkers": ["られ": "tap-passive", "させ": "tap-causative"],
                "godanMarkers": ["れ": "tap-passive", "せ": "tap-causative"]
            ])
            let engine = try engine(records, using: rules)
            for (base, lemma, voice) in bases {
                let form = base + suffix
                let prefix = "🧵 先週、"
                let text = prefix + form + "。次の日。"
                let range = TextSpan(prefix.utf16.count, (prefix + form).utf16.count)
                for offset in [range.start, range.end - 1] {
                    let candidate = try XCTUnwrap(engine.lookup(tap(text, at: offset)).candidates.first, form)
                    XCTAssertEqual(candidate.headword, lemma, form)
                    XCTAssertEqual(candidate.range.visible, form)
                    XCTAssertEqual(candidate.range.original, range)
                    XCTAssertEqual(candidate.range.segments, [range])
                    XCTAssertEqual(candidate.evidence.first?.kind, .morphology)
                    XCTAssertEqual(candidate.evidence.first?.steps, ["tap-ending", voice])
                }
            }
        }
    }

    func testGodanRows() throws {
        let examples = [("払う", "払わせ"), ("焼く", "焼かせ"), ("防ぐ", "防がせ"),
                        ("隠す", "隠させ"), ("待つ", "待たせ"), ("死ぬ", "死なせ"),
                        ("遊ぶ", "遊ばせ"), ("刻む", "刻ませ"), ("祈る", "祈らせ"),
                        ("一皮むく", "一皮むかせ")]
        for (lemma, surface) in examples {
            let stemEnding = try XCTUnwrap(surface.dropLast().last)
            let lemmaEnding = try XCTUnwrap(lemma.last)
            let rules = try rehearsalRules([
                "godanMarkers": ["せ": "row-causative"],
                "godanStemEndings": [String(stemEnding): String(lemmaEnding)]
            ])
            let engine = try engine([row(lemma, lemma, part: .verb, classes: [.godan])], using: rules)
            XCTAssertEqual(try engine.lookup(field(surface + "ました")).candidates.map(\.headword), [lemma])
        }
    }

    func testRankingReadingsSensesAndRepeatedRanges() throws {
        let form = "潜らせませんでした"
        let records = [
            row("first", "潜る", reading: "もぐる", senses: ["submerge", "take cover"],
                part: .verb, classes: [.godan]),
            row("second", "潜る", reading: "くぐる", senses: ["pass underneath"],
                part: .verb, classes: [.godan]),
            row("secondary", "潜る", reading: "もぐる", part: .verb, classes: [.godan],
                dictionary: "secondary", priority: 1),
            row("surface", form, dictionary: "secondary", priority: 1)
        ]
        let rules = try rehearsalRules([
            "endings": ["ません": "rank-short-ending", "ませんでした": "rank-long-ending"],
            "godanMarkers": ["せ": "rank-causative"],
            "godanStemEndings": ["ら": "る"]
        ])
        let engine = try engine(records, using: rules)
        let prefix = "🧵\(form)と"
        // The second occurrence is inside a long run with no lexical boundary around it.
        let extra = String(repeating: "周", count: 40)
        let text = prefix + extra + form + extra
        let start = (prefix + extra).utf16.count
        let range = TextSpan(start, start + form.utf16.count)
        let candidates = try engine.lookup(tap(text, at: start + 4)).candidates
        XCTAssertEqual(candidates.first?.range.original, range)
        let matches = candidates.filter { $0.range.original == range }
        XCTAssertEqual(matches.map(\.source.entryID), ["surface", "first", "first", "second", "secondary"])
        XCTAssertEqual(matches.map(\.reading), [nil, "もぐる", "もぐる", "くぐる", "もぐる"])
        XCTAssertEqual(matches.map(\.sense.gloss),
                       ["surface", "submerge", "take cover", "pass underneath", "secondary"])
        XCTAssertEqual(matches.first?.evidence.first?.kind, .direct)
        XCTAssertTrue(candidates.allSatisfy { $0.range.original.start == start })
        let first = try engine.lookup(tap(text, at: 3)).candidates
        XCTAssertEqual(first.first?.range.original, TextSpan(2, 2 + form.utf16.count))
    }

    func testVoiceRangeAfterNumbersInRepeatedMixedScriptText() throws {
        let examples: [(String, String, JapaneseVerbClass, String)] = [
            ("組み立てｻｾﾏｾﾝﾃﾞｼﾀ", "組み立てる", .ichidan, "8"),
            ("積み込まれませんでした", "積み込む", .godan, "４")
        ]
        let surrounding = String(repeating: "枝", count: 38)
        let rules = try rehearsalRules(["endings": ["ませんでした": "range-ending"]])
        for (form, lemma, verbClass, number) in examples {
            let engine = try engine([
                row("lemma", lemma, part: .verb, classes: [verbClass]),
                row("exact", form, dictionary: "secondary", priority: 1)
            ], using: rules)
            let emoji = "👩🏽‍🔧"
            let prefix = emoji + form + "、" + surrounding + number
            let text = prefix + form + surrounding
            for start in [emoji.utf16.count, prefix.utf16.count] {
                let range = TextSpan(start, start + form.utf16.count)
                let result = try engine.lookup(tap(text, at: range.end - 3))
                XCTAssertEqual(result.candidates.first?.range.original, range)
                let full = result.candidates.filter { $0.range.original == range }
                XCTAssertEqual(full.map(\.source.entryID), ["exact", "lemma"])
                XCTAssertTrue(full.allSatisfy { $0.range.visible == form && $0.range.segments == [range] })
                XCTAssertEqual(full.first?.evidence.first?.kind, .direct)
            }
            let numberTap = try engine.lookup(tap(text, at: prefix.utf16.count - number.utf16.count))
            XCTAssertFalse(numberTap.candidates.contains { $0.evidence.first?.kind == .morphology })
        }
    }

    func testVoiceCannotCrossDigitsOrPunctuationEvenWithDictionaryLookalikes() throws {
        for separator in ["3", "９", "Ⅲ", "ʼ", "・", "。", "🪴"] {
            let lemma = "積み込" + separator + "む"
            let form = "積み込" + separator + "まれました"
            let engine = try engine([row("lookalike", lemma, part: .verb, classes: [.godan])])
            XCTAssertTrue(try engine.lookup(field(form)).candidates.isEmpty, form)
            XCTAssertTrue(try engine.lookup(tap(form, at: form.utf16.count - 1)).candidates.isEmpty, form)
        }
    }

    func testSupplementalExactAndReadingWithoutLemma() throws {
        let form = "ほどかれませんでした"
        let surrounding = String(repeating: "景", count: 40)
        let text = surrounding + form + surrounding
        let span = TextSpan(surrounding.utf16.count, surrounding.utf16.count + form.utf16.count)
        let records = [
            DictionaryEntry(id: "exact", headword: form, senses: [Sense("Recorded expression")]),
            DictionaryEntry(id: "reading", headword: "解かれませんでした", reading: form,
                            senses: [Sense("Recorded reading")])
        ]
        let dictionary = LocalDictionary(id: "forms", title: "Synthetic", language: "ja", entries: records)
        let rules = try rehearsalRules([
            "endings": ["ませんでした": "reading-ending"],
            "godanStemEndings": ["か": "く"]
        ])
        let engine = try LookupEngine(generations: Self.generations, rules: rules, dictionaries: [dictionary])
        let matches = try engine.lookup(tap(text, at: span.end - 3)).candidates
        XCTAssertEqual(matches.map(\.source.entryID), ["exact", "reading"])
        XCTAssertEqual(matches.map { $0.evidence.first?.kind }, [.direct, .reading])
        XCTAssertTrue(matches.allSatisfy { $0.range.original == span })
    }

    func testEvidencePolicyAndMalformedForms() throws {
        let rules = try rehearsalRules([
            "ichidanMarkers": ["られ": "evidence-passive", "させ": "evidence-causative"],
            "godanMarkers": ["れ": "evidence-passive", "せ": "evidence-causative"],
            "godanStemEndings": ["ま": "む", "さ": "す", "ら": "る"]
        ])
        let engine = try engine([
            row("compatible", "調べる", part: .verb, classes: [.ichidan]),
            row("wrong-class", "調べる", part: .verb, classes: [.godan]),
            row("nonverb", "調べる", part: .noun),
            row("unknown", "調べる"),
            row("generic-verb", "調べる", part: .verb),
            row("mixed", "調べる", part: .verb, classes: [.godan], uncertain: true),
            row("wrong-godan-lemma", "調べす", part: .verb, classes: [.ichidan]),
            row("nonverb-lookalike", "鈴む", part: .noun),
            row("irregular", "余る", part: .verb, classes: [.irregular])
        ], using: rules)
        let matches = try engine.lookup(field("調べさせなかった")).candidates
        XCTAssertEqual(matches.map(\.source.entryID), ["compatible", "generic-verb", "mixed", "unknown"])
        XCTAssertNil(matches.last?.partOfSpeech)
        for form in ["調べさせなかた", "調べさせませんなかった", "調べさせなかったない",
                     "調べ-させました", "調べさせ、なかった", "調べさせ ました",
                     "鈴まれました", "余られました", "庇われなかった"] {
            XCTAssertTrue(try engine.lookup(field(form)).candidates.isEmpty, form)
        }
        for form in ["調べ-させました", "調べさせ、なかった"] {
            for offset in [0, form.utf16.count - 1] {
                XCTAssertTrue(try engine.lookup(tap(form, at: offset)).candidates.isEmpty, form)
            }
        }
    }

    func testDisabledMorphologyAndRevisionOneCompatibility() throws {
        let form = "並べさせなかった"
        let records = [row("base", "並べる", part: .verb, classes: [.ichidan]), row("exact", form)]
        let engine = try engine(records)
        XCTAssertEqual(try engine.lookup(field(form), morphologyLanguages: []).candidates.map(\.headword), [form])
        let original = try self.engine(records, using: revisionOneRules())
        XCTAssertEqual(try original.lookup(field(form)).candidates.map(\.headword), [form])
        for snapshot in [original, engine] {
            XCTAssertEqual(try snapshot.lookup(field("並べました")).candidates.map(\.headword), ["並べる"])
        }
    }

    func testRejectsOverlappingEndingsAndForeignProfiles() throws {
        let overlap = try rehearsalData(["endings": ["ました": "overlap-long", "た": "overlap-short"]])
        let foreign = try rehearsalData(languages: ["en"])
        for invalid in [overlap, foreign] {
            XCTAssertThrowsError(try LanguageRules(data: invalid)) {
                XCTAssertEqual($0 as? LookupError, .invalidRules("Japanese voice rules"))
            }
        }
    }
}
