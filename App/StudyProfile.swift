import Foundation

extension String {
    var containsControlCode: Bool {
        unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
    }
}

// Language identity for user-owned records. Accept language, script, region and variants.
struct LanguageTag: Hashable, Identifiable, Sendable {
    let rawValue: String
    var id: String { rawValue }
    var primary: String { String(rawValue.prefix { $0 != "-" }) }
    var title: String { Locale.current.localizedString(forIdentifier: rawValue) ?? rawValue }

    static let suggestions = ["en", "ja", "zh-Hans", "zh-Hant", "ko", "es", "fr", "de", "it", "pt", "ar", "vi"]
        .compactMap { LanguageTag($0) }

    private static let aliases = [
        "ara": "ar", "chi": "zh", "deu": "de", "dut": "nl", "eng": "en", "fas": "fa",
        "fra": "fr", "fre": "fr", "ger": "de", "hin": "hi", "ind": "id", "ita": "it", "iw": "he",
        "in": "id", "ji": "yi", "jpn": "ja", "kor": "ko", "msa": "ms", "nld": "nl", "nor": "no",
        "per": "fa", "por": "pt", "ron": "ro", "rum": "ro", "rus": "ru", "spa": "es", "tgl": "tl",
        "tha": "th", "tur": "tr", "vie": "vi", "zho": "zh"
    ]

    init?(_ input: String) {
        guard input.utf8.count <= 64, !input.containsControlCode else { return nil }
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "-").split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.first, (2...3).contains(first.count), Self.letters(first),
              !["und", "mul", "zxx", "mis"].contains(first) else { return nil }
        let base = Self.aliases[String(first)] ?? String(first)
        guard Locale.LanguageCode(base).isISOLanguage else { return nil }
        var result = [base]
        var remaining = parts.dropFirst()
        if let script = remaining.first, script.count == 4 && Self.letters(script) {
            result.append(script.capitalized)
            remaining = remaining.dropFirst()
        }
        if let region = remaining.first,
           (region.count == 2 && Self.letters(region)) ||
           (region.count == 3 && region.utf8.allSatisfy({ (48...57).contains($0) })) {
            result.append(region.uppercased())
            remaining = remaining.dropFirst()
        }
        var variants = Set<Substring>()
        for variant in remaining {
            let firstIsDigit = variant.utf8.first.map { (48...57).contains($0) } ?? false
            guard (5...8).contains(variant.count) || (variant.count == 4 && firstIsDigit),
                  variant.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }),
                  variants.insert(variant).inserted else { return nil }
            result.append(String(variant))
        }
        rawValue = result.joined(separator: "-")
    }

    private static func letters(_ value: Substring) -> Bool {
        value.utf8.allSatisfy { (97...122).contains($0) }
    }
}

struct StudyProfile: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let search: SearchSettings
    var inflectionLanguage: InflectionLanguage? = nil
}

struct ProfileOverview: Sendable {
    let profiles: [StudyProfile]
    let active: StudyProfile
}

struct ProfileDictionary: Identifiable, Equatable, Sendable {
    let dictionary: DictionaryInfo
    let enabled: Bool
    var sourceLanguage: LanguageTag? = nil
    var assignedLanguage: LanguageTag? = nil
    var definitionLanguage: LanguageTag? = nil
    var assignedDefinitionLanguage: LanguageTag? = nil

    var id: Int64 { dictionary.id }
    var termLanguage: LanguageTag? { sourceLanguage ?? assignedLanguage }

    static func studyLanguages(in dictionaries: [Self]) -> [LanguageTag] {
        Set(dictionaries.filter(\.enabled).compactMap(\.termLanguage)).sorted { $0.rawValue < $1.rawValue }
    }
}

enum ProfileError: LocalizedError {
    case invalidName, duplicateName, unavailable, dictionaryUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a profile name of 1 to 60 characters."
        case .duplicateName: "A profile with that name already exists."
        case .unavailable: "This profile is unavailable."
        case .dictionaryUnavailable: "This dictionary is unavailable in the active profile."
        }
    }
}

enum SearchEngine: String, CaseIterable, Identifiable, Sendable {
    case google, naver, baidu

    var id: Self { self }
    var title: String {
        switch self {
        case .google: "Google"
        case .naver: "Naver"
        case .baidu: "Baidu"
        }
    }
}

enum SearchLanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case arabic = "ar", dutch = "nl", english = "en", french = "fr", german = "de"
    case hindi = "hi", indonesian = "id", italian = "it", japanese = "ja", korean = "ko"
    case portuguese = "pt", russian = "ru", simplifiedChinese = "zh-CN", spanish = "es"
    case thai = "th", traditionalChinese = "zh-TW", turkish = "tr", vietnamese = "vi"

    var id: Self { self }
    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .simplifiedChinese: "Chinese (Simplified)"
        case .traditionalChinese: "Chinese (Traditional)"
        default: Locale.current.localizedString(forLanguageCode: rawValue) ?? rawValue
        }
    }
}

struct SearchSettings: Equatable, Sendable {
    let engine: SearchEngine
    let language: SearchLanguage

    var effectiveLanguage: SearchLanguage { engine == .google ? language : .automatic }

    func url(for query: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        switch engine {
        case .google:
            components.host = "www.google.com"
            components.path = "/search"
            var items = [URLQueryItem(name: "q", value: query)]
            if effectiveLanguage != .automatic {
                items.append(URLQueryItem(name: "lr", value: "lang_\(effectiveLanguage.rawValue)"))
            }
            components.queryItems = items
        case .naver:
            components.host = "m.search.naver.com"
            components.path = "/search.naver"
            components.queryItems = [URLQueryItem(name: "query", value: query)]
        case .baidu:
            components.host = "www.baidu.com"
            components.path = "/s"
            components.queryItems = [URLQueryItem(name: "wd", value: query)]
        }
        // Form decoders treat a literal plus as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}

enum BrowserAddress {
    enum InputError: LocalizedError {
        case invalidAddress, profileLoading, invalidSearch

        var errorDescription: String? {
            switch self {
            case .invalidAddress: "Enter a valid HTTP or HTTPS address."
            case .profileLoading: "Wait for the study profile to load, then search again."
            case .invalidSearch: "Enter a shorter search query."
            }
        }
    }

    static func resolve(_ raw: String, search: SearchSettings?) throws -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        guard !value.containsControlCode else { throw InputError.invalidAddress }

        if value.hasPrefix("//") || value.contains("://") {
            return try webURL(value.hasPrefix("//") ? "https:" + value : value)
        }
        let scheme = value.prefix { $0 != ":" }.lowercased()
        if value.contains(":") && ["http", "https", "file", "javascript", "data", "about", "mailto", "ftp",
                                  "tel", "sms", "ws", "wss", "blob"].contains(scheme) {
            throw InputError.invalidAddress
        }

        let authority = value.prefix { !"/?#".contains($0) }
        let hasSpace = authority.contains { $0.isWhitespace }
        if !hasSpace, !authority.isEmpty {
            let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let host = parts[0]
            let hasNumericPort = parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy(\.isASCII)
                && parts[1].allSatisfy(\.isNumber)
            let dottedHost = host.contains(".") && !host.hasPrefix(".")
                && (host.contains(where: \.isLetter) || host.split(separator: ".").count == 4)
            let bareAddress = authority.hasPrefix("[") || host.lowercased() == "localhost"
                || dottedHost || (!host.isEmpty && hasNumericPort)
            if bareAddress { return try webURL("https://" + value) }
        }
        if value.hasPrefix("/") || value.hasPrefix("\\") || value.hasPrefix(".\\") || value.hasPrefix("./")
            || value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:(?!\s)"#, options: .regularExpression) != nil
            || (!hasSpace && authority.contains("@") && !authority.hasPrefix("@")) {
            throw InputError.invalidAddress
        }

        guard let search else { throw InputError.profileLoading }
        guard value.utf8.count <= 2_048, let url = search.url(for: value) else { throw InputError.invalidSearch }
        return url
    }

    static func explicitPageURL(_ value: String) throws -> URL {
        guard !value.isEmpty, value.utf8.count <= 8_192,
              !value.containsControlCode, !value.contains(where: \.isWhitespace),
              let url = try? webURL(value) else { throw PageToolsError.invalidURL }
        return url
    }

    private static func webURL(_ value: String) throws -> URL {
        guard let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !host.contains("/"), !host.contains("\\"),
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true,
              let url = parts.url else {
            throw InputError.invalidAddress
        }
        return url
    }
}
