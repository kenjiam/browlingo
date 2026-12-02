import Foundation
import XCTest
@testable import BrowLingoCore

final class MatrixTests: XCTestCase {
    struct Example {
        let language: String
        let headword: String
        let form: String

        init(_ language: String, _ headword: String, _ form: String? = nil) {
            self.language = language
            self.headword = headword
            self.form = form ?? headword
        }
    }

    private let examples: [Example] = [
        .init("und", "marker"), .init("he", "נוֹרָה"), .init("hi", "चिराग़"), .init("lo", "ໂຄມ"),
        .init("kn", "ದೀಪ"), .init("km", "ចង្កៀង"), .init("th", "ตะเกียง"),
        .init("be", "мост", "МОСТ"), .init("bg", "мост", "МОСТ"), .init("br", "pont", "PONT"),
        .init("cs", "most", "MOST"), .init("da", "bro", "BRO"), .init("et", "sild", "SILD"),
        .init("fi", "silta", "SILTA"), .init("gd", "drochaid", "DROCHAID"),
        .init("gv", "droghad", "DROGHAD"), .init("haw", "alahaka", "ALAHAKA"),
        .init("hu", "híd", "HÍD"), .init("lv", "tilts", "TILTS"), .init("kk", "көпір", "КӨПІР"),
        .init("kw", "pons", "PONS"), .init("mn", "гүүр", "ГҮҮР"), .init("mt", "pont", "PONT"),
        .init("hy", "կամուրջ", "ԿԱՄՈՒՐՋ"), .init("nl", "fiets", "FIETS"),
        .init("no", "bru", "BRU"), .init("pl", "most", "MOST"), .init("pt", "ponte", "PONTE"),
        .init("sv", "bro", "BRO"), .init("tr", "ışık", "IŞIK"), .init("tok", "suno", "SUNO"),
        .init("cy", "pont", "PONT"), .init("aii", "ܫܠܵܡܵܐ", "ܫܠܡܐ"),
        .init("ar", "كِتَاب", "كتاب"), .init("ar-eg", "مِرْكِب", "مركب"),
        .init("fa", "آب", "آب"), .init("de", "Straße", "STRASSE"),
        .init("el", "φάρος", "ΦΑΡΟΣ"), .init("en", "lamp", "LAMP"),
        .init("eo", "lampo", "LAMPO"), .init("es", "lámpara", "LÁMPARA"),
        .init("eu", "argi", "ARGI"), .init("fr", "l’ombre", "L'OMBRE"),
        .init("ga", "solas", "SOLAS"), .init("grc", "λύχνος", "ΛΥΧΝΟΣ"),
        .init("id", "kafé", "KAFE"), .init("it", "caffè", "CAFFE"),
        .init("la", "lūmæ", "LUMAE"), .init("ja", "カヌー", "ｶﾇｰ"),
        .init("ka", "ხიდი"), .init("ko", "다리", "다리"),
        .init("ro", "măr", "MAR"), .init("ru", "ёлка", "елка"),
        .init("sga", "sólus", "SOLUS"), .init("sh", "most", "MOST"), .init("sq", "urë", "URË"),
        .init("tl", "iláw", "ILAW"), .init("uk", "п’єса", "П'ЄСА"), .init("vi", "đèn", "ĐÈN"),
        .init("yi", "לאָמפּ"), .init("yue", "街燈"), .init("zh", "灯")
    ]

    func testLanguageMatrixAndIsolation() throws {
        let rules = try LanguageRules.bundled()
        let generations = Generations(dictionaries: 1, settings: 1)
        for example in examples {
            let entry = DictionaryEntry(id: "sample", headword: example.headword,
                                        reading: "reading for " + example.language,
                                        senses: [Sense("gloss for " + example.language)])
            let dictionary = LocalDictionary(id: example.language, title: "Matrix " + example.language,
                                             language: example.language, entries: [entry])
            let decoy = LocalDictionary(id: "decoy", title: "Other language", language: "zxx",
                                        entries: [DictionaryEntry(id: "decoy", headword: example.headword,
                                                                  senses: [Sense("different gloss")])])
            let engine = try LookupEngine(generations: generations, rules: rules,
                                          dictionaries: [dictionary, decoy])
            for surface in [example.headword, example.form, entry.reading!] {
                let result = try engine.lookup(.init(languages: [example.language], source: .field(surface),
                                                     entryPoint: .field, generations: generations))
                XCTAssertEqual(result.candidates.map(\.headword), [example.headword], example.language)
                XCTAssertEqual(result.candidates.first?.reading, entry.reading, example.language)
                XCTAssertEqual(result.candidates.first?.sense.gloss, "gloss for " + example.language)
                XCTAssertEqual(result.candidates.first?.source.dictionaryID, example.language)
                XCTAssertEqual(result.candidates.first?.range.original, TextSpan(0, surface.utf16.count))
            }
            let disabled = try LookupEngine(generations: generations, rules: rules,
                                            dictionaries: [dictionary.withEnabled(false), decoy])
            XCTAssertTrue(try disabled.lookup(.init(languages: [example.language],
                source: .field(example.headword), entryPoint: .field,
                generations: generations)).candidates.isEmpty, example.language)
        }
    }

    func testLanguageSpecificMorphologyAndExplicitForms() throws {
        let examples: [(String, String, String, PartOfSpeech)] = [
            ("es", "nadábamos", "nadar", .verb), ("fr", "parlions", "parler", .verb),
            ("uk", "листами", "лист", .noun), ("eo", "lampojn", "lampo", .noun)
        ]
        let rules = try LanguageRules.bundled()
        let generations = Generations(dictionaries: 1, settings: 1)
        for (language, surface, base, part) in examples {
            let entry = DictionaryEntry(id: "base", headword: base, partOfSpeech: part,
                                        senses: [Sense("base")])
            let direct = DictionaryEntry(id: "form", headword: surface, partOfSpeech: part,
                                         senses: [Sense("recorded form")])
            let dictionary = LocalDictionary(id: "matrix", title: "Matrix", language: language,
                                             entries: [entry, direct])
            let engine = try LookupEngine(generations: generations, rules: rules,
                                          dictionaries: [dictionary])
            let results = try engine.lookup(.init(languages: [language], source: .field(surface),
                                                  entryPoint: .field, generations: generations)).candidates
            XCTAssertEqual(results.map(\.headword), [surface, base])
            XCTAssertEqual(results.map { $0.evidence.first?.kind }, [.direct, .morphology])
            XCTAssertTrue(results.allSatisfy { $0.range.visible == surface })
        }
    }

    func testMarkBearingAndRightToLeftFixtures() throws {
        let samples: [(String, String, String, Bool)] = [
            ("ar", "كِتَاب", "كتاب", true), ("aii", "ܫܠܵܡܵܐ", "ܫܠܡܐ", true),
            ("yi", "לאָמפּ", "לאמפ", false)
        ]
        let rules = try LanguageRules.bundled()
        let generations = Generations(dictionaries: 1, settings: 1)
        for (language, marked, bare, folded) in samples {
            let head = DictionaryEntry(id: "marked", headword: marked, reading: "marked",
                                       senses: [Sense("marked fixture")])
            let other = DictionaryEntry(id: "bare", headword: bare, reading: "bare",
                                        senses: [Sense("bare fixture")])
            for entries in [[head], [head, other]] {
                let dictionary = LocalDictionary(id: "rtl", title: "RTL fixture",
                                                 language: language, entries: entries)
                let engine = try LookupEngine(generations: generations, rules: rules,
                                              dictionaries: [dictionary])
                for word in [bare, marked] {
                    let original = "🙂 " + word + " 🙂"
                    let source = SourceText(documentID: "epub", revision: 4, unitID: "rtl",
                                            kind: .epub, original: original)
                    let result = try engine.lookup(.init(languages: [language], source: source,
                        entryPoint: .tap(originalUTF16: 3), generations: generations))
                    let expected = folded ? entries.count : (word == marked || entries.count == 2 ? 1 : 0)
                    XCTAssertEqual(result.candidates.count, expected, language)
                    for match in result.candidates {
                        XCTAssertEqual(match.range.original, TextSpan(3, 3 + word.utf16.count))
                        XCTAssertEqual(Array(match.range.visible.utf16), Array(word.utf16))
                    }
                }
            }
        }
    }
}
