import Foundation
import ImageIO

enum PublicationError: LocalizedError {
    case unsupported, unreadable, unsafePath, tooLarge, invalidEPUB, protectedEPUB, invalidMokuro
    case missingImage(String), mismatchedImage(String), noChapters, networkProtection

    var errorDescription: String? {
        switch self {
        case .unsupported: "Choose a DRM-free EPUB, a .mokuro file, or a folder containing a .mokuro file and its images."
        case .unreadable: "The selected item could not be read in Files."
        case .unsafePath: "The publication contains an unsafe or ambiguous file path."
        case .tooLarge: "This publication exceeds the local reader’s size limits."
        case .invalidEPUB: "The EPUB container, package, or chapter could not be read."
        case .protectedEPUB: "This EPUB uses DRM or unsupported encryption."
        case .invalidMokuro: "The .mokuro file could not be read as page and OCR data."
        case .missingImage(let name): "Missing page image: \(name). Choose the folder that contains the companion images."
        case .mismatchedImage(let name): "The companion image is invalid or its dimensions do not match the OCR: \(name)."
        case .noChapters: "The EPUB has no supported XHTML chapters in its reading order."
        case .networkProtection: "The reader could not enable its offline browser restrictions."
        }
    }
}

struct PublicationAsset: Sendable {
    let data: Data
    let mimeType: String
}

struct LocalPublication: Sendable {
    let title: String
    let pages: [String]
    let assets: [String: PublicationAsset]
    var containsOCRText = false
    var epubDigest: Data?

    static func html(title: String, head: String = "", body: String,
                     epubAttributes: (html: String, body: String)? = nil) -> PublicationAsset {
        // EPUB author rules can override the font fallback even with a plain html selector.
        let rootStyle = epubAttributes == nil
            ? ":root { color-scheme: light dark; font: 19px system-ui; }"
            : ":root { color-scheme: light dark; } :where(:root) { font: 19px system-ui; }"
        let document = """
            <!doctype html><html\(epubAttributes?.html ?? "")><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src browlingo-reader:; style-src 'unsafe-inline' browlingo-reader:; font-src browlingo-reader:; script-src 'none'; connect-src 'none'; form-action 'none'; base-uri 'none'">
            <title>\(ReaderHTML.escape(title))</title>
            <style>
            \(rootStyle)
            body { margin: 1rem auto; max-width: 45rem; padding: 0 .9rem; overflow-wrap: break-word; line-height: 1.5; }
            img { max-width: 100%; height: auto; }
            </style>\(head)</head><body\(epubAttributes?.body ?? "")>\(body)</body></html>
            """
        return PublicationAsset(data: Data(document.utf8), mimeType: "text/html")
    }
}

enum ReaderHTML {
    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

enum PublicationPath {
    static let scheme = "browlingo-reader"
    static let host = "local-publication"

    static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 1_024,
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.containsControlCode else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count <= 32 && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    static func resolve(_ reference: String, from containingFile: String) -> (path: String, fragment: String?)? {
        let parts = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let raw = parts.first, !raw.contains("?"),
              let decoded = String(raw).removingPercentEncoding,
              !decoded.hasPrefix("/"), !decoded.contains("\\"), !decoded.contains(":"),
              !decoded.containsControlCode else { return nil }
        let fragment = parts.count == 2 ? String(parts[1]).removingPercentEncoding : nil
        guard fragment?.containsControlCode != true else { return nil }
        if decoded.isEmpty { return fragment != nil ? (containingFile, fragment) : nil }
        var stack = containingFile.split(separator: "/").dropLast().map(String.init)
        for part in decoded.split(separator: "/", omittingEmptySubsequences: false) {
            if part == "." { continue }
            if part == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                guard !part.isEmpty else { return nil }
                stack.append(String(part))
            }
        }
        let path = stack.joined(separator: "/")
        return isSafe(path) ? (path, fragment) : nil
    }

    static func url(_ path: String, fragment: String? = nil) -> URL? {
        guard isSafe(path) else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.path = "/" + path
        parts.fragment = fragment
        return parts.url
    }

    static func path(of url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == scheme, parts.host == host, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.path.hasPrefix("/") else { return nil }
        let path = String(parts.path.dropFirst())
        return isSafe(path) ? path : nil
    }

    static func file(_ path: String, under root: URL) throws -> URL? {
        guard isSafe(path) else { throw PublicationError.unsafePath }
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        let result = root.appending(path: path).standardizedFileURL
        let canonical = result.resolvingSymlinksInPath()
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard canonical.path.hasPrefix(prefix), canonical.path == result.path else {
            throw PublicationError.unsafePath
        }
        guard FileManager.default.fileExists(atPath: canonical.path) else { return nil }
        guard try canonical.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw PublicationError.unsafePath
        }
        return canonical
    }
}

enum PublicationBytes {
    static let archiveLimit = 96 * 1_024 * 1_024
    static let imageLimit = 16 * 1_024 * 1_024

    static func read(_ url: URL, limit: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size <= UInt64(limit) else { throw PublicationError.tooLarge }
        try file.seek(toOffset: 0)
        let bytes = try file.read(upToCount: Int(size) + 1) ?? Data()
        guard bytes.count == Int(size) else { throw PublicationError.unreadable }
        return bytes
    }

    static func coordinated<T>(_ url: URL, read: (URL) throws -> T) throws -> T {
        try ReaderFile(url).coordinated(read)
    }
}

struct PublicationResume: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case epub, mokuroFolder, mokuroFiles }

    let kind: Kind
    let source: Data
    let images: Data?
    let title: String
    var index: Int
    var path: String

    private static let bookmarkLimit = 64 * 1_024
    private static let recordLimit = 144 * 1_024

    private var valid: Bool {
        !source.isEmpty && source.count <= Self.bookmarkLimit &&
            (images.map { !$0.isEmpty && $0.count <= Self.bookmarkLimit } ?? true) &&
            (kind == .mokuroFiles) == (images != nil) &&
            title.utf8.count <= 640 && (0..<2_000).contains(index) && PublicationPath.isSafe(path)
    }

    static func load(from file: URL) -> Self? {
        guard let data = try? PublicationBytes.read(file, limit: recordLimit),
              let item = try? PropertyListDecoder().decode(Self.self, from: data), item.valid else { return nil }
        return item
    }

    func save(to file: URL) throws {
        guard valid else { throw PublicationError.unreadable }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.recordLimit else { throw PublicationError.tooLarge }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    func startingIndex(in book: LocalPublication) -> Int {
        if book.pages.indices.contains(index), book.pages[index] == path { return index }
        return book.pages.firstIndex(of: path) ?? 0
    }

    static func bookmark(for url: URL) throws -> Data {
        guard url.isFileURL else { throw PublicationError.unsafePath }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        guard data.count <= bookmarkLimit else { throw PublicationError.tooLarge }
        return data
    }

    static func resolve(_ bookmark: Data, allowStale: Bool = false) throws -> URL {
        guard !bookmark.isEmpty, bookmark.count <= bookmarkLimit else { throw PublicationError.unreadable }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        guard url.isFileURL, !stale || allowStale else { throw PublicationError.unreadable }
        return url
    }
}

struct PublicationImage {
    let width: Int
    let height: Int
    let mime: String

    init?(_ bytes: Data) {
        guard bytes.count <= PublicationBytes.imageLimit else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              CGImageSourceGetCount(source) == 1, let type = CGImageSourceGetType(source) as String?,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
              let width = info[kCGImagePropertyPixelWidth as String] as? Int,
              let height = info[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= 8_192, height <= 8_192, width * height <= 32_000_000 else { return nil }
        switch type {
        case "public.jpeg": mime = "image/jpeg"
        case "public.png": mime = "image/png"
        case "org.webmproject.webp": mime = "image/webp"
        case "com.compuserve.gif": mime = "image/gif"
        default: return nil
        }
        let rotated = (5...8).contains(info[kCGImagePropertyOrientation as String] as? Int ?? 1)
        self.width = rotated ? height : width
        self.height = rotated ? width : height
    }
}

final class PublicationXML: NSObject, XMLParserDelegate {
    private var depth = 0
    private var nodes = 0
    private var exceeded = false
    private var forbidDeclarations = false
    private var unexpectedDeclaration = false
    var open: (String, [String: String], Int) -> Void = { _, _, _ in }
    var openQualified: ((String, String?, [String: String], Int) -> Void)?
    var close: (String, Int) -> Void = { _, _ in }
    var text: (String) -> Void = { _ in }

    func read(_ data: Data, html: Bool = false, forbidDeclarations: Bool = false) throws {
        self.forbidDeclarations = forbidDeclarations
        let source: String?
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            source = String(data: data, encoding: .utf16)
        } else {
            source = String(data: data, encoding: .utf8)
        }
        guard var xml = source, xml.range(of: "<!ENTITY", options: .caseInsensitive) == nil else {
            throw PublicationError.invalidEPUB
        }
        if xml.hasPrefix("\u{FEFF}") { xml.removeFirst() }
        if !forbidDeclarations, xml.hasPrefix("<?xml"), let end = xml.range(of: "?>") {
            xml.removeSubrange(..<end.upperBound)
        }
        if let start = xml.range(of: "<!DOCTYPE", options: .caseInsensitive) {
            guard !forbidDeclarations, let end = xml[start.upperBound...].firstIndex(of: ">"),
                  !xml[start.lowerBound..<end].contains("[") else { throw PublicationError.invalidEPUB }
            xml.removeSubrange(start.lowerBound...end)
        }
        guard xml.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else {
            throw PublicationError.invalidEPUB
        }
        if html {
            for (entity, scalar) in [("nbsp", 160), ("ndash", 8211), ("mdash", 8212), ("hellip", 8230), ("copy", 169)] {
                xml = xml.replacingOccurrences(of: "&\(entity);", with: "&#\(scalar);")
            }
        }

        let parser = XMLParser(data: forbidDeclarations ? data : Data(xml.utf8))
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), !exceeded, !unexpectedDeclaration else {
            throw exceeded ? PublicationError.tooLarge : PublicationError.invalidEPUB
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        depth += 1
        nodes += 1
        guard depth <= 64, nodes <= 60_000, attributeDict.count <= 64 else {
            exceeded = true
            parser.abortParsing()
            return
        }
        open(elementName.lowercased(), attributeDict, depth)
        openQualified?(elementName, namespaceURI, attributeDict, depth)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        close(elementName.lowercased(), depth)
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text(string) }
    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        guard forbidDeclarations else { return }
        unexpectedDeclaration = true
        parser.abortParsing()
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let value = String(data: CDATABlock, encoding: .utf8) { text(value) }
    }
}
