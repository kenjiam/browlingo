import Foundation

struct JapaneseWordClass: OptionSet, Hashable, Sendable {
    let rawValue: Int64

    static let ichidan = Self(rawValue: 1 << 0)
    static let godan = Self(rawValue: 1 << 1)
    static let suru = Self(rawValue: 1 << 2)
    static let kuru = Self(rawValue: 1 << 3)
    static let adjective = Self(rawValue: 1 << 4)

    init(rawValue: Int64) { self.rawValue = rawValue }

    init(dictionaryRules: String) {
        self = []
        for rule in dictionaryRules.split(whereSeparator: \.isWhitespace) {
            switch rule {
            case "v1", "v1-s": insert(.ichidan)
            case "v5", "v5aru", "v5b", "v5g", "v5k", "v5k-s", "v5m", "v5n", "v5r", "v5r-i",
                 "v5s", "v5t", "v5u", "v5u-s": insert(.godan)
            case "vs", "vs-i", "vs-s": insert(.suru)
            case "vk": insert(.kuru)
            case "adj-i", "adj-ix": insert(.adjective)
            default: break
            }
        }
    }
}

struct JapaneseTapContext: Sendable {
    let text: String
    let offset: Int // UTF-16 offset within text.
}

enum JapaneseInflection {
    struct Lemma: Hashable {
        let word: String
        let wordClass: JapaneseWordClass
    }

    struct Surface {
        let word: String
        let analyses: [Lemma]
    }

    // A, I, U and E rows of the nine godan endings.
    private static let godan = [
        (a: "わ", i: "い", u: "う", e: "え"), (a: "か", i: "き", u: "く", e: "け"),
        (a: "が", i: "ぎ", u: "ぐ", e: "げ"), (a: "さ", i: "し", u: "す", e: "せ"),
        (a: "た", i: "ち", u: "つ", e: "て"), (a: "な", i: "に", u: "ぬ", e: "ね"),
        (a: "ば", i: "び", u: "ぶ", e: "べ"), (a: "ま", i: "み", u: "む", e: "め"),
        (a: "ら", i: "り", u: "る", e: "れ"),
    ]
    private static let negative = ["なかった", "なくて", "なければ", "ない", "ず"]
    private static let polite = ["ませんでした", "ません", "ました", "ます", "ましょう"]
    private static let desire = ["たくなかった", "たくない", "たかった", "たい"]
    private static let progressive = ["いませんでした", "いなかった", "いました", "いません",
                                      "いない", "います", "いた", "いる"]
    private static let adjective = ["くなかった", "くなければ", "くなくて", "くない", "かった",
                                    "ければ", "くて", "く"]
    private static let soundChanges: [(past: String, te: String, endings: [String])] = [
        ("いた", "いて", ["く"]), ("いだ", "いで", ["ぐ"]), ("した", "して", ["す"]),
        ("った", "って", ["う", "つ", "る"]), ("んだ", "んで", ["ぬ", "ぶ", "む"]),
    ]
    private static let iku = ["行", "逝", "往", "い", "ゆ"]
    private static let endingKana: Set<Character> = ["い", "た", "だ", "て", "で", "ば", "ず", "ん",
                                                     "す", "う", "ろ", "よ", "る", "く"]

    static func isJapanese(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x3005, 0x303B, 0x3041...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF,
                 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F,
                 0xFE00...0xFE0F, 0x20000...0x323AF, 0xE0100...0xE01EF: true
            default: false
            }
        }
    }

    static func analyses(of word: String) -> [Lemma] {
        guard word.count <= 24, let last = word.last, endingKana.contains(last),
              word.allSatisfy(isJapanese) else { return [] }

        var results: [Lemma] = []
        var seen = Set<Lemma>()
        func add(_ word: String, _ wordClass: JapaneseWordClass) {
            guard word != "", results.count < 32 else { return }
            let lemma = Lemma(word: word, wordClass: wordClass)
            if seen.insert(lemma).inserted { results.append(lemma) }
        }

        basicForms(word, add: add)
        if let stem = afterDropping(word, oneOf: adjective), !stem.isEmpty {
            add(stem + "い", .adjective)
            if stem == "よ" { add("いい", .adjective) }
            if stem == "かっこよ" { add("かっこいい", .adjective) }
        }

        if let teForm = afterDropping(word, oneOf: progressive), teForm.hasSuffix("て") || teForm.hasSuffix("で") {
            basicForms(teForm, add: add)
        }

        // Potential, passive and causative bases act like ichidan verbs in subsequent inflections.
        var bases = [word] + results.filter { $0.wordClass == .ichidan }.map(\.word)
        var visited = Set<String>()
        for _ in 0..<2 {
            var next: [String] = []
            for base in bases where visited.insert(base).inserted {
                derivedForms(base) { lemma, wordClass in
                    add(lemma, wordClass)
                    if wordClass == .ichidan { next.append(lemma) }
                }
            }
            bases = next
        }
        return results.filter { $0.word != word }
    }

    // Recover a base before an ICU boundary when the user touches a suffix. The WebKit
    // context is a short run from a single text node. Require the span to contain the hit.
    static func surfaces(at tap: JapaneseTapContext, existing: [String]) -> [Surface] {
        let characters = Array(tap.text)
        var offset = tap.offset
        guard offset >= 0, characters.count <= 32, characters.allSatisfy(isJapanese),
              let hit = characters.firstIndex(where: {
            let width = String($0).utf16.count
            if offset < width { return true }
            offset -= width
            return false
        }) else { return existing.map { Surface(word: $0, analyses: analyses(of: $0)) } }

        var surfaces: [Surface] = []
        var seen = Set<String>()
        func append(_ spelling: String, requiresInflection: Bool) {
            let word = spelling.precomposedStringWithCompatibilityMapping
            guard seen.insert(word).inserted else { return }
            let generated = analyses(of: word)
            if !requiresInflection || !generated.isEmpty {
                surfaces.append(Surface(word: word, analyses: generated))
            }
        }

        for word in existing { append(word, requiresInflection: false) }
        let primaryCount = surfaces.count
        let left = max(0, hit - 12)
        let right = min(characters.count, hit + 12)
        guard right > hit else { return surfaces }
        for end in stride(from: right, through: hit + 1, by: -1) {
            let start = max(left, end - 20)
            for position in start...hit where end - position >= 2 {
                append(String(characters[position..<end]), requiresInflection: true)
            }
        }
        let recovered = surfaces.dropFirst(primaryCount).sorted { $0.word.count > $1.word.count }.prefix(48)
        return (Array(surfaces.prefix(primaryCount)) + Array(recovered)).enumerated().sorted {
            let a = $0.element.word.count
            let b = $1.element.word.count
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
    }

    private static func afterDropping(_ word: String, oneOf endings: [String]) -> String? {
        endings.first(where: { word.hasSuffix($0) }).map { String(word.dropLast($0.count)) }
    }

    private static func basicForms(_ word: String, add: (String, JapaneseWordClass) -> Void) {
        let plain = ["た", "て", "れば", "ろ", "よう"]
        for (endings, row) in [(negative, "a"), (polite + desire, "i"), (plain, "")] {
            guard let stem = afterDropping(word, oneOf: endings), !stem.isEmpty else { continue }
            if !stem.hasSuffix("来") { add(stem + "る", .ichidan) }
            if row != "" {
                for group in godan {
                    let kana = row == "a" ? group.a : group.i
                    if let base = afterDropping(stem, oneOf: [kana]), !base.isEmpty { add(base + group.u, .godan) }
                }
            }

            let suruStems = row == "a" ? ["し", "せ"] : ["し"]
            if let base = afterDropping(stem, oneOf: suruStems) {
                add(base + "する", .suru)
                add(base, .suru)
            }
            if stem.hasSuffix("来") { add(stem + "る", .kuru) }
            if let base = afterDropping(stem, oneOf: [row == "a" ? "こ" : "き"]) { add(base + "くる", .kuru) }
        }

        for change in soundChanges {
            guard let stem = afterDropping(word, oneOf: [change.past, change.te]), !stem.isEmpty else { continue }
            for ending in change.endings where ending != "く" || !iku.contains(where: { stem.hasSuffix($0) }) {
                add(stem + ending, .godan)
            }
        }
        if let stem = afterDropping(word, oneOf: ["った", "って"]), iku.contains(where: { stem.hasSuffix($0) }) {
            add(stem + "く", .godan)
        }
        if let stem = afterDropping(word, oneOf: ["しよう", "すれば", "しろ", "せよ"]) {
            add(stem + "する", .suru)
            add(stem, .suru)
        }
        if let stem = afterDropping(word, oneOf: ["来よう", "来れば", "来い"]) { add(stem + "来る", .kuru) }
        if let stem = afterDropping(word, oneOf: ["こよう", "くれば", "こい"]) { add(stem + "くる", .kuru) }
        for group in godan {
            if let stem = afterDropping(word, oneOf: [group.e + "ば"]), !stem.isEmpty { add(stem + group.u, .godan) }
        }
    }

    private static func derivedForms(_ word: String, add: (String, JapaneseWordClass) -> Void) {
        for suffix in ["させられる", "させる", "られる"] {
            guard let stem = afterDropping(word, oneOf: [suffix]) else { continue }
            if !stem.isEmpty, !stem.hasSuffix("来") { add(stem + "る", .ichidan) }
            if stem.hasSuffix("来") { add(stem + "る", .kuru) }
            if let kana = afterDropping(stem, oneOf: ["こ"]) { add(kana + "くる", .kuru) }
        }
        if let stem = afterDropping(word, oneOf: ["させられる", "させる", "される"]) {
            add(stem + "する", .suru)
            add(stem, .suru)
        }
        for group in godan {
            if let stem = afterDropping(word, oneOf: [group.a + "せられる", group.a + "せる",
                                                     group.a + "れる", group.e + "る"]),
               !stem.isEmpty { add(stem + group.u, .godan) }
        }
    }
}
