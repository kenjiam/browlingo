import BrowLingoCore
import CryptoKit
import Foundation

struct LanguagePackRelease: Codable, Equatable, Sendable {
    static let family = "browlingo-independent"
    static let byteLimit = 131_072
    static let supportedCodes = ["en", "ja", "ko"]

    let language: InflectionLanguage
    let schema: Int
    let revision: Int
    let size: Int
    let sha256: String

    var filename: String { "\(language.rawValue)-r\(revision)-\(sha256).json" }

    private struct Identity: Decodable {
        let family: String
        let language: InflectionLanguage
        let version: Int
        let revision: Int
    }

    func validate() throws {
        guard Self.supportedCodes.contains(language.rawValue), schema == 1,
              (1...1_000_000).contains(revision), (1...Self.byteLimit).contains(size),
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LanguagePackError.invalidData
        }
    }

    func checkedPack(_ data: Data) throws -> InstalledLanguageRules {
        try validate()
        guard data.count == size, Self.digest(data) == sha256 else { throw LanguagePackError.invalidData }
        let object = try PackJSON.object(data, limit: Self.byteLimit)
        try PackJSON.keys(object, required: ["family", "language", "version", "revision", "origin", "profiles"])
        guard let profiles = object["profiles"] as? [[String: Any]], profiles.count == 1,
              let profile = profiles.first else { throw LanguagePackError.invalidData }
        try PackJSON.keys(profile, required: ["languages", "normalization"],
                          optional: ["unspaced", "rules", "negativePrefixes", "particles", "phraseHead", "verbVoice"])
        if let voice = profile["verbVoice"] {
            guard let object = voice as? [String: Any] else { throw LanguagePackError.invalidData }
            try PackJSON.keys(object, required: ["endings", "ichidanMarkers", "ichidanLemmaEnding",
                                                 "godanMarkers", "godanStemEndings"])
        }
        if let rules = profile["rules"] as? [[String: Any]] {
            for rule in rules {
                try PackJSON.keys(rule, required: ["id", "type", "from", "to"],
                                  optional: ["part", "minStem", "undouble", "chain"])
            }
        }
        let identity = try JSONDecoder().decode(Identity.self, from: data)
        guard identity.family == Self.family, identity.language == language,
              identity.version == schema, identity.revision == revision else { throw LanguagePackError.invalidData }
        let rules = try LanguageRules(data: data, onlyLanguage: language.rawValue)
        return InstalledLanguageRules(release: self, rules: rules)
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct InstalledLanguageRules: Sendable {
    let release: LanguagePackRelease
    let rules: LanguageRules
}

struct LanguagePackCatalog: Codable, Sendable {
    static let byteLimit = 8_192
    let family: String
    let format: Int
    let packs: [LanguagePackRelease]

    static func read(_ bytes: Data) throws -> Self {
        let object = try PackJSON.object(bytes, limit: byteLimit)
        try PackJSON.keys(object, required: ["family", "format", "packs"])
        guard let rows = object["packs"] as? [[String: Any]],
              (1...LanguagePackRelease.supportedCodes.count).contains(rows.count) else {
            throw LanguagePackError.invalidData
        }
        for row in rows {
            try PackJSON.keys(row, required: ["language", "schema", "revision", "size", "sha256"])
        }
        let catalog = try JSONDecoder().decode(Self.self, from: bytes)
        guard catalog.family == LanguagePackRelease.family, catalog.format == 1,
              Set(catalog.packs.map(\.language)).count == catalog.packs.count else { throw LanguagePackError.invalidData }
        for release in catalog.packs { try release.validate() }
        return catalog
    }
}

protocol LanguagePackTransport: Sendable {
    func fetch(_ url: URL, limit: Int) async throws -> Data
}

private final class NoPackRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GitHubLanguagePackTransport: LanguagePackTransport {
    func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard url.scheme == "https", url.host == "raw.githubusercontent.com", url.port == nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/kenjiam/browlingo/main/IndependentLanguagePacks/") else { throw LanguagePackError.invalidData }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoPackRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.expectedContentLength <= Int64(limit) else { throw LanguagePackError.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw LanguagePackError.invalidData }
            data.append(byte)
        }
        return data
    }
}

actor LanguagePackStore {
    static let production = LanguagePackStore(directory: URL.applicationSupportDirectory.appending(path: "Browlingo"))
    private static let origin = URL(string: "https://raw.githubusercontent.com/kenjiam/browlingo/main/IndependentLanguagePacks/")!

    private struct Stored: Codable {
        let family: String
        let release: LanguagePackRelease
        // Keep the accepted release even after a user removes its bytes or the payload is corrupt.
        let payload: String?

        init(release: LanguagePackRelease, data: Data?) {
            family = LanguagePackRelease.family
            self.release = release
            payload = data?.base64EncodedString()
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            family = try values.decode(String.self, forKey: .family)
            release = try values.decode(LanguagePackRelease.self, forKey: .release)
            payload = try? values.decodeIfPresent(String.self, forKey: .payload)
        }

        var installed: InstalledLanguageRules? {
            guard let payload, let data = Data(base64Encoded: payload) else { return nil }
            return try? release.checkedPack(data)
        }
    }

    private let directory: URL
    private let transport: any LanguagePackTransport
    private var busy = Set<InflectionLanguage>()

    init(directory: URL, transport: any LanguagePackTransport = GitHubLanguagePackTransport()) {
        self.directory = directory.appending(path: "IndependentLanguagePacks", directoryHint: .isDirectory)
        self.transport = transport
    }

    func installed() -> [InflectionLanguage: InstalledLanguageRules] {
        var packs: [InflectionLanguage: InstalledLanguageRules] = [:]
        for language in LanguagePackRelease.supportedCodes.compactMap(InflectionLanguage.init(rawValue:)) {
            if let stored = try? read(language), let installed = stored.installed {
                packs[language] = installed
            }
        }
        return packs
    }

    func catalog() async throws -> LanguagePackCatalog {
        let bytes = try await transport.fetch(Self.origin.appending(path: "catalog.json"), limit: LanguagePackCatalog.byteLimit)
        return try LanguagePackCatalog.read(bytes)
    }

    func install(_ language: InflectionLanguage) async throws {
        guard busy.insert(language).inserted else { throw LanguagePackError.alreadyRunning }
        defer { busy.remove(language) }
        let previous = try read(language)
        let manifest = try await catalog()
        guard let release = manifest.packs.first(where: { $0.language == language }) else { throw LanguagePackError.unavailable }
        if let previous {
            guard release.revision >= previous.release.revision else { throw LanguagePackError.changedRelease }
            if release.revision == previous.release.revision {
                guard release == previous.release else { throw LanguagePackError.changedRelease }
                if previous.installed != nil { return }
            }
        }
        let bytes = try await transport.fetch(Self.origin.appending(path: release.filename), limit: release.size)
        _ = try release.checkedPack(bytes)
        try Task.checkCancellation()
        try write(Stored(release: release, data: bytes))
    }

    func remove(_ language: InflectionLanguage) throws {
        guard !busy.contains(language) else { throw LanguagePackError.alreadyRunning }
        if let previous = try read(language) {
            try write(Stored(release: previous.release, data: nil))
        }
    }

    private func file(for language: InflectionLanguage) -> URL {
        directory.appending(path: "\(language.rawValue).json")
    }

    private func read(_ language: InflectionLanguage) throws -> Stored? {
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: self.file(for: language)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
        defer { try? file.close() }
        let max = 2 * LanguagePackRelease.byteLimit
        guard let bytes = try file.read(upToCount: max + 1), bytes.count <= max else { throw LanguagePackError.invalidData }
        let stored = try JSONDecoder().decode(Stored.self, from: bytes)
        guard stored.family == LanguagePackRelease.family, stored.release.language == language else {
            throw LanguagePackError.invalidData
        }
        try stored.release.validate()
        return stored
    }

    private func write(_ stored: Stored) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(stored)
        try encoded.write(to: file(for: stored.release.language), options: .atomic)
    }
}

#if DEBUG
struct OfflineFixturePackTransport: LanguagePackTransport {
    let assets: [String: Data]

    func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard let bytes = assets[url.lastPathComponent], bytes.count <= limit else { throw LanguagePackError.unavailable }
        return bytes
    }
}
#endif
