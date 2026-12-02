import Foundation

struct LanguagePack: Decodable, Sendable {
    let version: Int
    let origin: String
    let profiles: [Profile]

    struct Profile: Decodable, Sendable {
        let languages: [String]
        let normalization: [String]
        let unspaced: Bool?
        let rules: [Rule]?
        let negativePrefixes: [String]?
        let particles: [String]?
        let phraseHead: Bool?
    }

    struct Rule: Decodable, Sendable {
        let id: String
        let type: Kind
        let from: String
        let to: String
        let part: PartOfSpeech?
        let minStem: Int?
        let undouble: Bool?
        let chain: Bool?

        enum Kind: String, Decodable, Sendable { case exact, suffix }
    }
}

public struct LanguageRules: Sendable {
    private let profiles: [String: LanguagePack.Profile]
    public let version: Int
    public let origin: String

    public static let exact = Self()

    private init() {
        profiles = [:]
        version = 1
        origin = "BrowLingoCore exact matching"
    }

    /// Generate keys for a persistent index using the same normalization as the query.
    public func indexKey(_ value: String, language: String, lane: IndexKey.Lane) -> String {
        lane == .reading ? readingKey(value, language: language) : key(value, language: language)
    }

    public init(data: Data, onlyLanguage: String? = nil) throws {
        guard data.count <= 131_072 else { throw LookupError.invalidRules("pack size") }
        let pack: LanguagePack
        do {
            pack = try JSONDecoder().decode(LanguagePack.self, from: data)
        } catch {
            throw LookupError.invalidRules("pack syntax or fields")
        }
        guard pack.version == 1, !pack.origin.isEmpty, pack.origin.utf8.count <= 256,
              pack.profiles.count <= 64 else { throw LookupError.invalidRules("pack version or header") }
        let validOperations: Set<String> = [
            "case", "turkishCase", "width", "marks", "apostrophe", "hyphen", "japanese",
            "korean", "radicals", "german", "russian", "latin", "greek", "semiticMarks"
        ]
        var profiles: [String: LanguagePack.Profile] = [:]
        for profile in pack.profiles {
            let rules = profile.rules ?? []
            let tokens = (profile.negativePrefixes ?? []) + (profile.particles ?? [])
            guard (1...64).contains(profile.languages.count), profile.normalization.count <= 8,
                  profile.normalization.allSatisfy(validOperations.contains),
                  rules.count <= 128, tokens.count <= 32,
                  tokens.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 32 && !$0.contains(where: \.isWhitespace) }),
                  Set(rules.map(\.id)).count == rules.count,
                  rules.allSatisfy({ rule in
                      !rule.id.isEmpty && rule.id.utf8.count <= 64
                          && !rule.from.isEmpty && rule.from.utf8.count <= 128
                          && rule.to.utf8.count <= 128
                          && (0...Limits.spanGraphemes).contains(rule.minStem ?? 0)
                  }) else { throw LookupError.invalidRules("profile bounds") }
            for language in profile.languages {
                guard Self.validID(language), profiles.updateValue(profile, forKey: language) == nil else {
                    throw LookupError.invalidRules("duplicate or malformed language")
                }
            }
        }
        if let onlyLanguage, Set(profiles.keys) != Set([onlyLanguage]) {
            throw LookupError.invalidRules("pack language")
        }
        self.profiles = profiles
        self.version = pack.version
        self.origin = pack.origin
    }

    static func validID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.prefix(33).count <= 32 else { return false }
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        return parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0)
            }
        }
    }

    private func profile(_ language: String) -> LanguagePack.Profile? { profiles[language] }

    func isUnspaced(_ language: String) -> Bool {
        // Preserve exact CJK span discovery without a downloadable morphology profile.
        profile(language)?.unspaced ?? (language == "zh" || language == "ja")
    }

    func key(_ value: String, language: String) -> String {
        var value = value.precomposedStringWithCanonicalMapping
        for operation in profile(language)?.normalization ?? ["width", "case"] {
            switch operation {
            case "case":
                value = value.lowercased()
            case "turkishCase":
                value = value.replacingOccurrences(of: "İ", with: "i")
                    .replacingOccurrences(of: "I", with: "ı").lowercased()
            case "width":
                value = mapScalars(value) { scalar in
                    if scalar.value == 0x3000 { return UnicodeScalar(0x20) }
                    if (0xFF01...0xFF5E).contains(scalar.value) {
                        return UnicodeScalar(scalar.value - 0xFEE0)
                    }
                    return scalar
                }
            case "marks":
                value = mapScalars(value.decomposedStringWithCanonicalMapping) { scalar in
                    switch scalar.properties.generalCategory {
                    case .nonspacingMark, .spacingMark, .enclosingMark: return nil
                    default: return scalar
                    }
                }
            case "semiticMarks":
                value = mapScalars(value) { scalar in
                    let code = scalar.value
                    return (0x064B...0x0652).contains(code) || code == 0x0670
                        || (0x0730...0x074A).contains(code) ? nil : scalar
                }
            case "apostrophe":
                value = value.replacingOccurrences(of: "’", with: "'")
                    .replacingOccurrences(of: "ʼ", with: "'")
            case "hyphen":
                value = value.replacingOccurrences(of: "‐", with: "-")
                    .replacingOccurrences(of: "‑", with: "-")
            case "japanese":
                value = value.precomposedStringWithCompatibilityMapping
                value = mapScalars(value) { scalar in
                    if (0x30A1...0x30F6).contains(scalar.value) {
                        return UnicodeScalar(scalar.value - 0x60)
                    }
                    return scalar
                }
            case "korean":
                value = value.precomposedStringWithCompatibilityMapping
            case "radicals":
                value = value.unicodeScalars.map { scalar in
                    let string = String(scalar)
                    return (0x2F00...0x2FD5).contains(scalar.value)
                        ? string.precomposedStringWithCompatibilityMapping : string
                }.joined()
            case "greek":
                value = value.replacingOccurrences(of: "ς", with: "σ")
            case "german":
                value = value.replacingOccurrences(of: "ß", with: "ss")
            case "russian":
                value = value.replacingOccurrences(of: "ё", with: "е")
            case "latin":
                value = value.replacingOccurrences(of: "æ", with: "ae")
                    .replacingOccurrences(of: "œ", with: "oe")
            default:
                // Only validated, built-in operations reach this switch.
                break
            }
        }
        return value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
    }

    func readingKey(_ value: String, language: String) -> String {
        let normalized = key(value, language: language)
        guard language == "zh" else { return normalized }
        let separators: Set<Character> = ["'", "’", "-", "‐", "·"]
        return normalized.lowercased().filter { !$0.isWhitespace && !separators.contains($0) }
    }

    private func mapScalars(_ value: String,
                            _ transform: (UnicodeScalar) -> UnicodeScalar?) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if let mapped = transform(scalar) { scalars.append(mapped) }
        }
        return String(scalars)
    }

    struct Derivation: Hashable, Sendable {
        let term: String
        let steps: [String]
        let part: PartOfSpeech?
    }

    func derive(_ term: String, language: String) -> [Derivation] {
        guard let profile = profile(language) else { return [] }
        let words = term.split(separator: " ").map(String.init)
        guard let first = words.first else { return [] }
        var results: [Derivation] = []
        var seen: Set<Derivation> = []

        func add(_ derived: Derivation) {
            guard results.count < Limits.termsPerSpan + 1,
                  !derived.term.isEmpty, derived.term != term,
                  derived.term.utf8.count <= Limits.termBytes,
                  seen.insert(derived).inserted else { return }
            results.append(derived)
        }

        let rules = profile.rules ?? []
        for derived in apply(rules, to: term) { add(derived) }
        let phrase = (2...8).contains(words.count) && words.allSatisfy(WordSpans.isWordToken)
        if phrase && profile.phraseHead == true {
            let trailing = words.dropFirst().joined(separator: " ")
            for derived in apply(rules, to: first) where derived.part == .verb {
                add(Derivation(term: derived.term + " " + trailing,
                               steps: ["phrase-head"] + derived.steps, part: .verb))
            }
        }
        if phrase && (profile.negativePrefixes ?? []).contains(first) {
            let remainder = words.dropFirst().joined(separator: " ")
            add(Derivation(term: remainder, steps: ["negative-imperative"], part: .verb))
        }
        if phrase, (3...6).contains(words.count), let last = words.last, (profile.particles ?? []).contains(last) {
            let step = "particle-gap(\(words.count - 2))"
            add(Derivation(term: first + " " + last, steps: [step], part: .verb))
            for derived in apply(rules, to: first) where derived.part == .verb {
                add(Derivation(term: derived.term + " " + last,
                               steps: [step] + derived.steps, part: .verb))
            }
        }
        return results
    }

    private func apply(_ rules: [LanguagePack.Rule], to term: String) -> [Derivation] {
        var output: [Derivation] = []
        var queue = [Derivation(term: term, steps: [], part: nil)]
        var cursor = 0
        while cursor < queue.count && output.count <= Limits.termsPerSpan {
            let item = queue[cursor]
            cursor += 1
            for rule in rules {
                guard !item.steps.contains(rule.id),
                      item.part == nil || rule.part == nil || item.part == rule.part,
                      let next = replacement(rule, in: item.term), next != item.term else { continue }
                let derivation = Derivation(term: next, steps: item.steps + [rule.id],
                                            part: rule.part ?? item.part)
                output.append(derivation)
                if output.count > Limits.termsPerSpan { break }
                if rule.chain == true && derivation.steps.count < 3 { queue.append(derivation) }
            }
        }
        return output
    }

    private func replacement(_ rule: LanguagePack.Rule, in term: String) -> String? {
        switch rule.type {
        case .exact:
            return term == rule.from ? rule.to : nil
        case .suffix:
            guard !term.contains(where: \.isWhitespace), term.hasSuffix(rule.from) else { return nil }
            var stem = term.dropLast(rule.from.count)
            if rule.undouble == true {
                guard let last = stem.last, "bdgklmnprst".contains(last),
                      stem.dropLast().last == last else { return nil }
                stem = stem.dropLast()
            }
            guard stem.count >= (rule.minStem ?? 1) else { return nil }
            return String(stem) + rule.to
        }
    }
}
