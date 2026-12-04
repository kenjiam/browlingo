import CryptoKit
import Foundation

enum EPUBPublication {
    private struct Package {
        var title = ""
        var version = ""
        var items: [String: Item] = [:]
        var spine: [String] = []
        var hasUnambiguousManifest = true
    }

    private struct Item {
        let path: String
        let mime: String
    }

    private static let raster = Set(["image/png", "image/jpeg", "image/gif", "image/webp"])
    private static let fontLimit = 4 * 1_024 * 1_024
    private static let fontExtensions = Set(["woff", "woff2", "ttf", "otf"])
    private static let opfNamespace = "http://www.idpf.org/2007/opf"

    static func open(_ url: URL) throws -> LocalPublication {
        try PublicationBytes.coordinated(url) { file in
            let data = try PublicationBytes.read(file, limit: PublicationBytes.archiveLimit)
            do { return try open(data, fallbackTitle: url.deletingPathExtension().lastPathComponent) }
            catch DictionaryImportError.limitsExceeded { throw PublicationError.tooLarge }
            catch DictionaryImportError.unsupportedArchive { throw PublicationError.protectedEPUB }
            catch is DictionaryImportError { throw PublicationError.invalidEPUB }
        }
    }

    static func open(_ data: Data, fallbackTitle: String) throws -> LocalPublication {
        guard data.count <= PublicationBytes.archiveLimit else { throw PublicationError.tooLarge }
        let zip = try BoundedZIP(bytes: data, expandedLimit: PublicationBytes.archiveLimit, entryLimit: 5_000,
                                 retainOversizeMember: { fontExtensions.contains(($0 as NSString).pathExtension.lowercased()) }) { raw in
            let name = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            guard PublicationPath.isSafe(name) else { throw PublicationError.unsafePath }
            guard name == raw else { return nil }
            switch (name as NSString).pathExtension.lowercased() {
            case "jpg", "jpeg", "png", "gif", "webp": return PublicationBytes.imageLimit
            case "opf", "xhtml", "html", "htm": return 2 * 1_024 * 1_024
            case "xml", "css": return 512 * 1_024
            case let ext where fontExtensions.contains(ext): return fontLimit
            default: return name == "mimetype" ? 32 : nil
            }
        }
        guard try zip.read("mimetype") == Data("application/epub+zip".utf8) else { throw PublicationError.invalidEPUB }

        let obfuscated = try obfuscatedFontPaths(in: zip)
        let container = PublicationXML()
        var packagePath: String?
        container.open = { name, attributes, _ in
            if name == "rootfile", packagePath == nil,
               let path = attributes["full-path"], PublicationPath.isSafe(path) {
                packagePath = path
            }
        }
        try container.read(zip.read("META-INF/container.xml"))
        guard let packagePath else { throw PublicationError.invalidEPUB }
        let package = try parsePackage(zip.read(packagePath), path: packagePath)
        guard package.version.hasPrefix("2.") || package.version.hasPrefix("3.") else { throw PublicationError.invalidEPUB }
        if !obfuscated.isEmpty {
            let fonts = Set(package.items.values.compactMap { item in
                FontFormat(item).map { _ in Data(item.path.utf8) }
            })
            guard package.hasUnambiguousManifest,
                  obfuscated.allSatisfy({ fonts.contains(Data($0.utf8)) }) else {
                throw PublicationError.protectedEPUB
            }
        }
        guard !package.spine.isEmpty else { throw PublicationError.noChapters }
        guard package.spine.count <= 2_000, package.items.count <= 5_000 else { throw PublicationError.tooLarge }
        let chapters = package.spine.compactMap { package.items[$0] }.filter { $0.mime == "application/xhtml+xml" || $0.mime == "text/html" }
        guard !chapters.isEmpty else { throw PublicationError.noChapters }

        var assets: [String: PublicationAsset] = [:]
        for item in package.items.values where !obfuscated.contains(item.path) &&
            assets[item.path] == nil && zip.contains(item.path) {
            if raster.contains(item.mime), let data = try? zip.read(item.path, limit: PublicationBytes.imageLimit),
               let image = PublicationImage(data), image.mime == item.mime {
                assets[item.path] = PublicationAsset(data: data, mimeType: item.mime)
            } else if item.mime == "text/css", let data = try? zip.read(item.path, limit: 512 * 1_024),
                      String(data: data, encoding: .utf8) != nil {
                assets[item.path] = PublicationAsset(data: data, mimeType: item.mime)
            } else if let format = FontFormat(item), let data = try? zip.read(item.path, limit: fontLimit),
                      format.accepts(data) {
                assets[item.path] = PublicationAsset(data: data, mimeType: format.rawValue)
            }
        }

        let title = package.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = String((title.isEmpty ? fallbackTitle : title).prefix(200))
        let chapterPaths = chapters.map(\.path)
        let navigable = Set(chapterPaths)
        let mime = assets.mapValues(\.mimeType)
        var expanded = assets.values.reduce(0) { $0 + $1.data.count }
        for path in chapterPaths where assets[path] == nil {
            let safe = try chapter(zip.read(path, limit: 2 * 1_024 * 1_024), at: path,
                                   title: displayTitle, navigable: navigable, media: mime)
            expanded += safe.data.count
            guard expanded <= PublicationBytes.archiveLimit else { throw PublicationError.tooLarge }
            assets[path] = safe
        }
        guard chapterPaths.allSatisfy({ assets[$0]?.mimeType == "text/html" }) else { throw PublicationError.invalidEPUB }
        return LocalPublication(title: displayTitle, pages: chapterPaths, assets: assets,
                                epubDigest: Data(SHA256.hash(data: data)))
    }

    private static func obfuscatedFontPaths(in zip: BoundedZIP) throws -> Set<String> {
        let path = "META-INF/encryption.xml"
        let matching = zip.names.filter { $0.lowercased() == path.lowercased() }
        guard !matching.isEmpty else { return [] }
        guard matching == [path] else { throw PublicationError.protectedEPUB }

        enum Field { case method, cipher, reference, complete }
        let container = "urn:oasis:names:tc:opendocument:xmlns:container"
        let encryption = "http://www.w3.org/2001/04/xmlenc#"
        let algorithms = Set(["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"])
        let entries = Set(zip.names.map { Data($0.utf8) })
        let parser = PublicationXML()
        var parents: [String] = []
        var resources: Set<String> = []
        var field = Field.complete
        var valid = true
        parser.openQualified = { name, namespace, attrs, depth in
            guard valid else { return }
            let parent = parents.last
            parents.append(name)
            switch (depth, name, namespace) {
            case (1, "encryption", container) where attrs.isEmpty:
                break
            case (2, "EncryptedData", encryption) where attrs.isEmpty && field == .complete:
                field = .method
            case (3, "EncryptionMethod", encryption) where field == .method &&
                attrs.count == 1 && algorithms.contains(attrs["Algorithm"] ?? ""):
                field = .cipher
            case (3, "CipherData", encryption) where field == .cipher && attrs.isEmpty:
                field = .reference
            case (4, "CipherReference", encryption) where field == .reference && parent == "CipherData":
                guard attrs.count == 1, let uri = attrs["URI"], let file = obfuscatedPath(uri),
                      entries.contains(Data(file.utf8)), let size = zip.expandedSize(of: file), size > 0,
                      resources.insert(file).inserted else {
                    valid = false
                    return
                }
                field = .complete
            default:
                valid = false
            }
        }
        parser.close = { _, depth in
            guard valid else { return }
            _ = parents.popLast()
            if depth == 2, field != .complete { valid = false }
        }
        parser.text = { value in
            if !value.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { valid = false }
        }
        do { try parser.read(zip.read(path), forbidDeclarations: true) }
        catch { throw PublicationError.protectedEPUB }
        guard valid, parents.isEmpty, !resources.isEmpty else { throw PublicationError.protectedEPUB }
        return resources
    }

    private static func obfuscatedPath(_ uri: String) -> String? {
        // CipherReference paths are relative to the container root.
        guard uri.utf8.count <= 3_072, !uri.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
            return nil
        }
        let reserved: Set<UInt8> = [0x23, 0x25, 0x2F, 0x3A, 0x3F, 0x5C] // URI syntax and path separators.
        let segments = uri.split(separator: "/", omittingEmptySubsequences: false)
        let decoded = segments.compactMap { segment -> String? in
            guard let value = String(segment).removingPercentEncoding,
                  !value.utf8.contains(where: reserved.contains) else { return nil }
            return value
        }
        let path = decoded.joined(separator: "/")
        guard decoded.count == segments.count, decoded.first?.lowercased() != "meta-inf",
              PublicationPath.isSafe(path) else { return nil }
        return path
    }

    private static func parsePackage(_ data: Data, path: String) throws -> Package {
        let parser = PublicationXML()
        var package = Package()
        var stack: [String] = []
        var itemIDs: Set<String> = []
        var itemPaths: Set<String> = []
        var seenManifest = false
        var canonicalPackage = false
        var titleDepth: Int?
        parser.openQualified = { localName, namespace, attrs, depth in
            let name = localName.lowercased()
            let parent = stack.last
            stack.append(name)
            if depth == 1, name == "package" {
                package.version = attrs["version"] ?? ""
                canonicalPackage = localName == "package" && namespace == opfNamespace && attrs["xml:base"] == nil
            }
            if name == "manifest", depth == 2 {
                if seenManifest || !canonicalPackage || localName != "manifest" ||
                    namespace != opfNamespace || attrs["xml:base"] != nil {
                    package.hasUnambiguousManifest = false
                }
                seenManifest = true
            }
            if name == "title", parent == "metadata", package.title.isEmpty { titleDepth = depth }
            if name == "item", parent == "manifest" {
                guard let id = attrs["id"], let href = attrs["href"], let mime = attrs["media-type"] else {
                    package.hasUnambiguousManifest = false
                    return
                }
                if !itemIDs.insert(id).inserted || id.isEmpty || depth != 3 || localName != "item" || namespace != opfNamespace ||
                    attrs["xml:base"] != nil {
                    package.hasUnambiguousManifest = false
                }
                if let target = PublicationPath.resolve(href, from: path), target.fragment == nil {
                    if href.utf8.contains(0x23) || !itemPaths.insert(target.path).inserted {
                        package.hasUnambiguousManifest = false
                    }
                    if package.items[id] == nil { package.items[id] = Item(path: target.path, mime: mime.lowercased()) }
                }
            }
            if name == "itemref", parent == "spine", let id = attrs["idref"] { package.spine.append(id) }
        }
        parser.close = { _, depth in
            if titleDepth == depth { titleDepth = nil }
            _ = stack.popLast()
        }
        parser.text = { value in
            if titleDepth != nil, package.title.count < 200 { package.title.append(contentsOf: value.prefix(200 - package.title.count)) }
        }
        try parser.read(data)
        return package
    }

    private enum FontFormat: String {
        case woff = "font/woff", woff2 = "font/woff2", ttf = "font/ttf", otf = "font/otf"

        init?(_ item: Item) {
            switch ((item.path as NSString).pathExtension.lowercased(), item.mime) {
            case ("woff", "font/woff"), ("woff", "application/font-woff"): self = .woff
            case ("woff2", "font/woff2"): self = .woff2
            case ("ttf", "font/ttf"), ("ttf", "application/font-sfnt"): self = .ttf
            case ("otf", "font/otf"), ("otf", "application/font-sfnt"), ("otf", "application/vnd.ms-opentype"): self = .otf
            default: return nil
            }
        }

        func accepts(_ data: Data) -> Bool {
            let trueType = 0x00010000
            let openType = 0x4F54544F // OTTO
            func field(_ index: Int, _ width: Int = 4) -> Int {
                data[index..<(index + width)].reduce(0) { ($0 << 8) | Int($1) }
            }
            guard data.count >= 12 else { return false }
            let signature = field(0)
            switch self {
            case .woff, .woff2:
                let headerSize = self == .woff ? 44 : 48
                let recordSize = self == .woff ? 20 : 2
                guard data.count >= headerSize, signature == (self == .woff ? 0x774F4646 : 0x774F4632),
                      [trueType, openType].contains(field(4)), field(8) == data.count,
                      field(12, 2) > 0, field(14, 2) == 0,
                      (12 + 16 * field(12, 2)...fontLimit).contains(field(16)) else { return false }
                let directoryEnd = headerSize + recordSize * field(12, 2)
                guard directoryEnd < data.count else { return false }
                // The WOFF2 header is only a size hint. WebKit decodes and validates the font.
                if self == .woff2 { return (1...(data.count - directoryEnd)).contains(field(20)) }
                var sfntSize = 12 + 16 * field(12, 2)
                for record in stride(from: headerSize, to: directoryEnd, by: recordSize) {
                    let offset = field(record + 4)
                    let length = field(record + 8)
                    let originalLength = field(record + 12)
                    guard offset >= directoryEnd, offset.isMultiple(of: 4), offset <= data.count,
                          length <= data.count - offset, length <= originalLength else { return false }
                    sfntSize += (originalLength + 3) & ~3
                    guard sfntSize <= fontLimit else { return false }
                }
                return sfntSize == field(16)
            case .ttf, .otf:
                guard signature == trueType || (self == .otf && signature == openType) else { return false }
                let directoryEnd = 12 + 16 * field(4, 2)
                guard directoryEnd > 12, directoryEnd < data.count else { return false }
                var tags: Set<Int> = []
                for record in stride(from: 12, to: directoryEnd, by: 16) {
                    let offset = field(record + 8)
                    guard tags.insert(field(record)).inserted, offset >= directoryEnd, offset.isMultiple(of: 4),
                          offset <= data.count, field(record + 12) <= data.count - offset else { return false }
                }
                let hasOutlines = signature == trueType
                    ? tags.contains(0x676C7966) && tags.contains(0x6C6F6361) // glyf and loca
                    : tags.contains(0x43464620) || tags.contains(0x43464632) // CFF or CFF2
                return hasOutlines
            }
        }
    }

    private static let tags = Set([
        "p", "div", "span", "section", "article", "aside", "main", "header", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "pre", "code", "kbd", "samp", "em", "strong", "b", "i", "u", "s", "del", "ins", "small", "sub", "sup",
        "abbr", "cite", "q", "mark", "ruby", "rb", "rt", "rp", "figure", "figcaption", "ol", "ul", "li", "dl", "dt", "dd",
        "table", "caption", "thead", "tbody", "tfoot", "tr", "th", "td", "a", "img", "br", "hr"
    ])
    private static let voidTags = Set(["img", "br", "hr"])
    private static let drop = Set(["script", "iframe", "frame", "object", "embed", "svg", "math", "audio", "video", "form", "template", "style"])
    private static let textAttributes = Set(["id", "class", "lang", "dir", "title", "alt", "colspan", "rowspan", "width", "height", "style"])

    private struct ChapterStyle {
        let media: String
        var css = ""
        var bytes = 0
        var valid = true

        var canEmit: Bool {
            guard valid, !css.isEmpty else { return false }
            var scanner = CSSImportScanner(css)
            return scanner.canEmit()
        }

        mutating func append(_ text: String) {
            guard valid, bytes + text.utf8.count <= 64 * 1_024, !text.utf8.contains(0x3C) else {
                valid = false
                return
            }
            bytes += text.utf8.count
            css.append(text)
        }
    }

    // Scan bounded style text for import at-keywords. WebKit still parses the stylesheet under the reader CSP.
    private struct CSSImportScanner {
        private let input: [Unicode.Scalar]
        private var index = 0

        init(_ css: String) {
            let normalized = css.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\u{C}", with: "\n")
                .replacingOccurrences(of: "\0", with: "\u{FFFD}")
            input = Array(normalized.unicodeScalars)
        }

        private var current: Unicode.Scalar? { index < input.count ? input[index] : nil }
        private var next: Unicode.Scalar? { index + 1 < input.count ? input[index + 1] : nil }

        mutating func canEmit() -> Bool {
            while let scalar = current {
                switch scalar {
                case "/" where next == "*":
                    index += 2
                    guard consumeComment() else { return false }
                case "\"", "'":
                    guard consumeString(quote: scalar) else { return false }
                case "@", "#":
                    index += 1
                    guard let name = consumeName(), scalar != "@" || name != "import" else { return false }
                case _ where Self.isName(scalar) || scalar == "\\":
                    guard let name = consumeName() else { return false }
                    if name == "url", current == "(" {
                        guard consumeURL() else { return false }
                    }
                default:
                    index += 1
                }
            }
            return true
        }

        private mutating func consumeComment() -> Bool {
            while let scalar = current {
                index += 1
                if scalar == "*", current == "/" {
                    index += 1
                    return true
                }
            }
            return false
        }

        private mutating func consumeString(quote: Unicode.Scalar) -> Bool {
            index += 1
            while let scalar = current {
                switch scalar {
                case quote:
                    index += 1
                    return true
                case "\n":
                    return false
                case "\\" where next == "\n":
                    index += 2
                case "\\":
                    guard consumeEscape() != nil else { return false }
                default:
                    index += 1
                }
            }
            return false
        }

        private mutating func consumeURL() -> Bool {
            index += 1
            skipWhitespace()
            // A quoted URL uses ordinary function and string tokens.
            if current == "\"" || current == "'" { return true }
            while let scalar = current {
                switch scalar {
                case ")":
                    index += 1
                    return true
                case " ", "\t", "\n":
                    skipWhitespace()
                    guard current == ")" else { return false }
                case "\"", "'", "(":
                    return false
                case "\\":
                    guard consumeEscape() != nil else { return false }
                default:
                    guard scalar.value >= 0x20, scalar.value != 0x7F else { return false }
                    index += 1
                }
            }
            return false
        }

        private mutating func consumeName() -> String? {
            var name = String.UnicodeScalarView()
            while let scalar = current {
                let decoded: Unicode.Scalar
                if Self.isName(scalar) {
                    decoded = scalar
                    index += 1
                } else if scalar == "\\" {
                    guard let escaped = consumeEscape() else { return nil }
                    decoded = escaped
                } else {
                    break
                }
                let value = decoded.value
                name.append((65...90).contains(value) ? (Unicode.Scalar(value + 32) ?? decoded) : decoded)
            }
            return String(name)
        }

        private mutating func consumeEscape() -> Unicode.Scalar? {
            index += 1
            guard let first = current, first != "\n" else { return nil }
            guard Self.hexValue(first) != nil else {
                index += 1
                return first
            }
            var value: UInt32 = 0
            for _ in 0..<6 {
                guard let scalar = current, let digit = Self.hexValue(scalar) else { break }
                value = value * 16 + digit
                index += 1
            }
            if let scalar = current, Self.isWhitespace(scalar) { index += 1 }
            return value == 0 ? "\u{FFFD}" : (Unicode.Scalar(value) ?? "\u{FFFD}")
        }

        private mutating func skipWhitespace() {
            while let scalar = current, Self.isWhitespace(scalar) { index += 1 }
        }

        private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || scalar == "\t" || scalar == "\n"
        }

        private static func isName(_ scalar: Unicode.Scalar) -> Bool {
            scalar == "-" || scalar == "_" || scalar.value >= 0x80 ||
                ("0"..."9").contains(scalar) || ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar)
        }

        private static func hexValue(_ scalar: Unicode.Scalar) -> UInt32? {
            switch scalar.value {
            case 48...57: scalar.value - 48
            case 65...70: scalar.value - 55
            case 97...102: scalar.value - 87
            default: nil
            }
        }
    }

    private static func attribute(_ key: String, _ value: String?) -> String {
        guard let value, value.utf8.count <= 4_096 else { return "" }
        return " \(key)=\"\(ReaderHTML.escape(value))\""
    }

    private static func rootAttributes(_ attrs: [String: String]) -> String {
        ["id", "class", "lang", "dir", "style"].map { key in
            attribute(key, key == "lang" ? attrs["xml:lang"] ?? attrs[key] : attrs[key])
        }.joined()
    }

    private static func chapter(_ bytes: Data, at path: String, title: String,
                                navigable: Set<String>, media: [String: String]) throws -> PublicationAsset {
        let parser = PublicationXML()
        var body: [String] = []
        var head: [String] = []
        var htmlAttributes = ""
        var bodyAttributes = ""
        var bodyDepth: Int?
        var hasHTMLRoot = false
        var insideHead = false
        var style: ChapterStyle?
        var styleBudget = 128 * 1_024
        var cut: Int?
        func destination(_ value: String?) -> (path: String, fragment: String?)? {
            value.flatMap { PublicationPath.resolve($0, from: path) }
        }
        parser.openQualified = { localName, namespace, attrs, depth in
            let name = localName.lowercased()
            let html = namespace == nil || namespace == "" || namespace == "http://www.w3.org/1999/xhtml"
            if style != nil { style?.valid = false; return }
            if html, depth == 1, name == "html" {
                hasHTMLRoot = true
                htmlAttributes = rootAttributes(attrs)
            }
            if html, depth == 2, name == "head", hasHTMLRoot { insideHead = true }
            if html, insideHead, depth == 3, name == "style", styleBudget > 0,
               attrs["media"].map({ $0.utf8.count <= 4_096 }) != false,
               attrs["type"] == nil || attrs["type"]?.lowercased() == "text/css" {
                style = ChapterStyle(media: attribute("media", attrs["media"]))
                return
            }
            if name == "body", bodyDepth == nil {
                bodyDepth = depth
                if html, depth == 1 || (depth == 2 && hasHTMLRoot) { bodyAttributes = rootAttributes(attrs) }
                return
            }
            if bodyDepth == nil {
                if name == "link", attrs["rel"]?.lowercased() == "stylesheet",
                   let ref = destination(attrs["href"]), media[ref.path] == "text/css",
                   let url = PublicationPath.url(ref.path) {
                    head.append("<link rel=\"stylesheet\" href=\"\(ReaderHTML.escape(url.absoluteString))\">")
                }
                return
            }
            if cut != nil { return }
            if drop.contains(name) { cut = depth; return }
            guard tags.contains(name) else { return }
            var markup = "<" + name
            for key in textAttributes.sorted() {
                markup += attribute(key, attrs[key])
            }
            if name == "a", let ref = destination(attrs["href"]), navigable.contains(ref.path),
               let url = PublicationPath.url(ref.path, fragment: ref.fragment) {
                markup += " href=\"\(ReaderHTML.escape(url.absoluteString))\""
            }
            if name == "img" {
                guard let ref = destination(attrs["src"]), let mime = media[ref.path], raster.contains(mime),
                      let url = PublicationPath.url(ref.path) else { return }
                markup += " src=\"\(ReaderHTML.escape(url.absoluteString))\""
            }
            body.append(markup + ">")
        }
        parser.close = { name, depth in
            if let captured = style, depth == 3 {
                style = nil
                // The HTML parser treats style contents as raw text. Only re-emit text without markup delimiters.
                if captured.canEmit {
                    let markup = "<style\(captured.media)>\(captured.css)</style>"
                    if markup.utf8.count <= styleBudget {
                        head.append(markup)
                        styleBudget -= markup.utf8.count
                    }
                }
                return
            }
            if depth == 2, name == "head" { insideHead = false }
            if cut == depth { cut = nil; return }
            guard cut == nil, let root = bodyDepth else { return }
            if root == depth { bodyDepth = nil; return }
            if tags.contains(name), !voidTags.contains(name) { body.append("</\(name)>") }
        }
        parser.text = { value in
            if style != nil { style?.append(value) }
            else if bodyDepth != nil, cut == nil { body.append(ReaderHTML.escape(value)) }
        }
        try parser.read(bytes, html: true)
        guard !body.isEmpty else { throw PublicationError.invalidEPUB }
        return LocalPublication.html(title: title, head: head.joined(), body: body.joined(),
                                     epubAttributes: (htmlAttributes, bodyAttributes))
    }
}
