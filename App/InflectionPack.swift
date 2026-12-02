import Foundation

struct InflectionLanguage: RawRepresentable, Hashable, Identifiable, Codable, Sendable {
    let rawValue: String

    static let japanese = Self(rawValue: "ja")!
    static let english = Self(rawValue: "en")!
    static let initialChoices = [japanese, english]

    init?(rawValue: String) {
        guard (2...3).contains(rawValue.utf8.count), rawValue.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let language = Self(rawValue: raw) else { throw LanguagePackError.invalidData }
        self = language
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var id: String { rawValue }
    var title: String { Locale.current.localizedString(forLanguageCode: rawValue) ?? rawValue }
}

enum LanguagePackError: LocalizedError {
    case invalidData, unavailable, changedRelease, alreadyRunning

    var errorDescription: String? {
        switch self {
        case .invalidData: "The language pack failed validation."
        case .unavailable: "The language pack could not be downloaded. Try again when connected."
        case .changedRelease: "The server advertised a changed or older release. Your installed pack was kept."
        case .alreadyRunning: "A change to this language pack is already in progress."
        }
    }
}

enum PackJSON {
    static func object(_ bytes: Data, limit: Int) throws -> [String: Any] {
        guard !bytes.isEmpty, bytes.count <= limit, String(data: bytes, encoding: .utf8) != nil else {
            throw LanguagePackError.invalidData
        }
        var insideString = false
        var escaped = false
        var depth = 0
        var members = 0
        for byte in bytes {
            if insideString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { insideString = false }
            } else {
                switch byte {
                case 34: insideString = true
                case 91, 123: depth += 1
                case 93, 125: depth -= 1
                case 58: members += 1
                default: break
                }
                guard (0...8).contains(depth) else { throw LanguagePackError.invalidData }
            }
        }
        guard let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              members == memberCount(value) else { throw LanguagePackError.invalidData }
        return value
    }

    private static func memberCount(_ value: Any) -> Int {
        if let object = value as? [String: Any] {
            return object.values.reduce(object.count) { $0 + memberCount($1) }
        }
        if let array = value as? [Any] { return array.reduce(0) { $0 + memberCount($1) } }
        return 0
    }

    static func keys(_ object: [String: Any], required: Set<String>, optional: Set<String> = []) throws {
        let keys = Set(object.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else {
            throw LanguagePackError.invalidData
        }
    }

    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 32 && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }
    }
}

struct InflectionPack: Sendable {
    static let byteLimit = 98_304
    static let versionLimit = 1_000_000

    enum Stage: String, Codable, Hashable, Sendable { case surface, base, connector }

    struct WordClass: Decodable, Sendable {
        let id: String
        let tags: [String]
        let legacyBit: Int64?
    }

    struct Rule: Decodable, Sendable {
        let suffix: String
        let replacement: String
        let stages: [Stage]?
        let next: Stage?
        let wordClass: String?
        let whole: Bool?
        let minStem: Int?
        let requireStemSuffix: [String]?
        let excludeStemSuffix: [String]?
        let alternate: Bool?
    }

    struct Lemma: Hashable {
        let word: String
        let wordClass: String
        let alternate: Bool
        let wholeWord: Bool
    }

    private struct Payload: Decodable {
        let format: Int
        let language: InflectionLanguage
        let version: Int
        let classes: [WordClass]
        let rules: [Rule]
    }

    let language: InflectionLanguage
    let version: Int
    let classes: [String: WordClass]
    private let indexed: [Stage: [Character: [Rule]]]

    init(data: Data) throws {
        let object = try PackJSON.object(data, limit: Self.byteLimit)
        try PackJSON.keys(object, required: ["format", "language", "version", "classes", "rules"])
        guard let classes = object["classes"] as? [[String: Any]], (1...16).contains(classes.count),
              let rules = object["rules"] as? [[String: Any]], (1...512).contains(rules.count) else {
            throw LanguagePackError.invalidData
        }
        for entry in classes {
            try PackJSON.keys(entry, required: ["id", "tags"], optional: ["legacyBit"])
        }
        for rule in rules {
            try PackJSON.keys(rule, required: ["suffix", "replacement"], optional: [
                "stages", "next", "wordClass", "whole", "minStem", "requireStemSuffix", "excludeStemSuffix", "alternate"
            ])
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.format == 1, (1...Self.versionLimit).contains(payload.version) else {
            throw LanguagePackError.invalidData
        }
        var byClass: [String: WordClass] = [:]
        var legacyBits = Set<Int64>()
        for entry in payload.classes {
            guard PackJSON.identifier(entry.id), (1...32).contains(entry.tags.count),
                  entry.tags.allSatisfy(PackJSON.identifier), Set(entry.tags).count == entry.tags.count,
                  byClass[entry.id] == nil else { throw LanguagePackError.invalidData }
            if let bit = entry.legacyBit {
                guard payload.language == .japanese, [1, 2, 4, 8, 16].contains(bit), legacyBits.insert(bit).inserted else {
                    throw LanguagePackError.invalidData
                }
            }
            byClass[entry.id] = entry
        }
        var index: [Stage: [Character: [Rule]]] = [:]
        for rule in payload.rules {
            let stages = rule.stages ?? [.surface]
            guard let last = rule.suffix.last, Self.literal(rule.suffix), Self.literal(rule.replacement, empty: true),
                  rule.wordClass != nil || rule.next != nil,
                  rule.wordClass.map({ byClass[$0] != nil }) ?? true,
                  !stages.isEmpty, stages.count <= 3, Set(stages).count == stages.count,
                  rule.next != .surface, (0...8).contains(rule.minStem ?? 1),
                  Self.stemConditions(rule.requireStemSuffix), Self.stemConditions(rule.excludeStemSuffix) else {
                throw LanguagePackError.invalidData
            }
            for stage in stages { index[stage, default: [:]][last, default: []].append(rule) }
        }
        language = payload.language
        version = payload.version
        self.classes = byClass
        indexed = index
    }

    private static func literal(_ value: String, empty: Bool = false) -> Bool {
        (empty || !value.isEmpty) && value.utf8.count <= 96 && value.count <= 24
            && value == value.precomposedStringWithCompatibilityMapping
            && value.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || CharacterSet.nonBaseCharacters.contains($0) }
    }

    private static func stemConditions(_ values: [String]?) -> Bool {
        guard let values else { return true }
        return !values.isEmpty && values.count <= 8 && values.allSatisfy { literal($0) }
    }

    private struct State: Hashable {
        let word: String
        let stage: Stage
    }

    func analyses(of word: String) -> [Lemma] {
        guard let last = word.last, indexed[.surface]?[last] != nil, word.count <= 32, word.utf8.count <= 128,
              word.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || CharacterSet.nonBaseCharacters.contains($0) })
        else { return [] }
        let initial = State(word: word, stage: .surface)
        var frontier = [initial]
        var visited = Set(frontier)
        var seen = Set<Lemma>()
        var results: [Lemma] = []
        var remainingChecks = 2_048
        for _ in 0..<4 {
            var next: [State] = []
            for state in frontier {
                guard let last = state.word.last else { continue }
                for rule in indexed[state.stage]?[last] ?? [] {
                    guard remainingChecks > 0 else { return results }
                    remainingChecks -= 1
                    guard state.word.hasSuffix(rule.suffix) else { continue }
                    let stem = String(state.word.dropLast(rule.suffix.count))
                    if rule.whole == true {
                        guard stem.isEmpty else { continue }
                    } else {
                        guard stem.count >= (rule.minStem ?? 1) else { continue }
                    }
                    guard rule.requireStemSuffix?.contains(where: { stem.hasSuffix($0) }) ?? true,
                          !(rule.excludeStemSuffix?.contains(where: { stem.hasSuffix($0) }) ?? false) else { continue }
                    let result = stem + rule.replacement
                    guard !result.isEmpty, result.count <= 32, result.utf8.count <= 128 else { continue }
                    if let tag = rule.wordClass, result != word {
                        let lemma = Lemma(word: result, wordClass: tag, alternate: rule.alternate ?? false,
                                          wholeWord: rule.whole == true)
                        if seen.insert(lemma).inserted { results.append(lemma) }
                        if results.count >= 40 { return results }
                    }
                    if let stage = rule.next, visited.count < 96 {
                        let state = State(word: result, stage: stage)
                        if visited.insert(state).inserted { next.append(state) }
                    }
                }
            }
            if next.isEmpty { break }
            frontier = next
        }
        return results
    }
}

struct JapaneseTapContext: Sendable {
    let text: String
    let offset: Int

    // WebKit supplies a bounded text run and UTF-16 hit offset.
    func nearbySpans() -> [String] {
        let characters = Array(text)
        var remaining = offset
        guard remaining >= 0, characters.count <= 32, let hit = characters.firstIndex(where: {
            let width = String($0).utf16.count
            if remaining < width { return true }
            remaining -= width
            return false
        }) else { return [] }
        let right = min(characters.count, hit + 12)
        let left = max(0, hit - 12)
        var spans: [String] = []
        for end in stride(from: right, through: hit + 1, by: -1) {
            let start = max(left, end - 20)
            for position in start...hit where end - position >= 2 {
                spans.append(String(characters[position..<end]))
            }
        }
        return spans
    }
}

// Latin phrases are searched only within a short contiguous run around this exact UTF-16 hit.
struct LatinTapContext: Sendable {
    let text: String
    let offset: Int

    private static let words = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}\p{M}])[\p{Latin}][\p{Latin}\p{M}]*(?:['’][\p{Latin}][\p{Latin}\p{M}]*)*(?![\p{L}\p{N}\p{M}])"#
    )

    func candidates() -> [String] {
        let source = text as NSString
        guard offset >= 0, offset < source.length, let matcher = Self.words else { return [] }
        let lower = max(0, offset - 160)
        let upper = min(source.length, offset + 161)
        let window = NSRange(location: lower, length: upper - lower)
        let runs = matcher.matches(in: text, range: window).map(\.range)
        guard let hit = runs.firstIndex(where: { NSLocationInRange(offset, $0) }) else { return [] }

        func joined(_ left: Int, _ right: Int) -> Bool {
            let edge = NSMaxRange(runs[left])
            let gap = NSRange(location: edge, length: runs[right].location - edge)
            return gap.length > 0 && source.substring(with: gap).unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains)
        }

        var first = hit
        var last = hit
        while first > max(0, hit - 3), joined(first - 1, first) { first -= 1 }
        while last < min(runs.count - 1, hit + 3), joined(last, last + 1) { last += 1 }
        let word = source.substring(with: runs[hit])
        guard word.utf8.count <= 128 else { return [] }
        var candidates: [String] = []
        for length in stride(from: min(4, last - first + 1), through: 1, by: -1) {
            let start = max(first, hit - length + 1)
            let end = min(hit, last - length + 1)
            guard start <= end else { continue }
            for index in start...end {
                let phrase = runs[index..<(index + length)].map { source.substring(with: $0) }.joined(separator: " ")
                if phrase.utf8.count <= 128 { candidates.append(phrase) }
            }
        }
        return candidates
    }
}
