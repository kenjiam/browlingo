import CryptoKit
import Foundation

struct LanguagePackRelease: Codable, Equatable, Sendable {
    let language: InflectionLanguage
    let version: Int
    let size: Int
    let sha256: String

    var filename: String { "\(language.rawValue)-v\(version).json" }

    func validate() throws {
        guard (1...InflectionPack.versionLimit).contains(version), (1...InflectionPack.byteLimit).contains(size),
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LanguagePackError.invalidData
        }
    }

    func checkedPack(_ data: Data) throws -> InflectionPack {
        try validate()
        guard data.count == size, Self.digest(data) == sha256 else { throw LanguagePackError.invalidData }
        let pack = try InflectionPack(data: data)
        guard pack.language == language, pack.version == version else { throw LanguagePackError.invalidData }
        return pack
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct LanguagePackCatalog: Codable, Sendable {
    static let byteLimit = 8_192
    let format: Int
    let packs: [LanguagePackRelease]

    static func read(_ bytes: Data) throws -> Self {
        let object = try PackJSON.object(bytes, limit: byteLimit)
        try PackJSON.keys(object, required: ["format", "packs"])
        guard let rows = object["packs"] as? [[String: Any]],
              (1...32).contains(rows.count) else { throw LanguagePackError.invalidData }
        for row in rows { try PackJSON.keys(row, required: ["language", "version", "size", "sha256"]) }
        let catalog = try JSONDecoder().decode(Self.self, from: bytes)
        guard catalog.format == 1, Set(catalog.packs.map(\.language)).count == catalog.packs.count else {
            throw LanguagePackError.invalidData
        }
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
              url.path.hasPrefix("/kenjiam/browlingo/main/LanguagePacks/") else { throw LanguagePackError.invalidData }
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
    private static let origin = URL(string: "https://raw.githubusercontent.com/kenjiam/browlingo/main/LanguagePacks/")!

    private struct Installed: Codable {
        let release: LanguagePackRelease
        let data: Data
    }

    private let directory: URL
    private let transport: any LanguagePackTransport
    private var busy = Set<InflectionLanguage>()

    init(directory: URL, transport: any LanguagePackTransport = GitHubLanguagePackTransport()) {
        self.directory = directory.appending(path: "InstalledLanguagePacks", directoryHint: .isDirectory)
        self.transport = transport
    }

    func installed() -> [InflectionLanguage: InflectionPack] {
        var packs: [InflectionLanguage: InflectionPack] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names.sorted().prefix(32) where name.hasSuffix(".json") {
            guard let language = InflectionLanguage(rawValue: String(name.dropLast(5))) else { continue }
            if let stored = try? read(language), let pack = try? stored.release.checkedPack(stored.data) {
                packs[language] = pack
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
        let manifest = try await catalog()
        guard let release = manifest.packs.first(where: { $0.language == language }) else { throw LanguagePackError.unavailable }
        if let previous = try? read(language), (try? previous.release.checkedPack(previous.data)) != nil {
            guard release.version >= previous.release.version else { throw LanguagePackError.changedRelease }
            if release.version == previous.release.version {
                guard release == previous.release else { throw LanguagePackError.changedRelease }
                return
            }
        } else if installed().count >= 32 {
            throw LanguagePackError.invalidData
        }
        let bytes = try await transport.fetch(Self.origin.appending(path: release.filename), limit: release.size)
        _ = try release.checkedPack(bytes)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(Installed(release: release, data: bytes))
        try encoded.write(to: file(for: language), options: .atomic)
    }

    func remove(_ language: InflectionLanguage) throws {
        guard !busy.contains(language) else { throw LanguagePackError.alreadyRunning }
        let url = file(for: language)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func file(for language: InflectionLanguage) -> URL {
        directory.appending(path: "\(language.rawValue).json")
    }

    private func read(_ language: InflectionLanguage) throws -> Installed {
        let file = try FileHandle(forReadingFrom: file(for: language))
        defer { try? file.close() }
        let max = 2 * InflectionPack.byteLimit
        guard let bytes = try file.read(upToCount: max + 1), bytes.count <= max else { throw LanguagePackError.invalidData }
        let previous = try JSONDecoder().decode(Installed.self, from: bytes)
        guard previous.release.language == language else { throw LanguagePackError.invalidData }
        return previous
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
