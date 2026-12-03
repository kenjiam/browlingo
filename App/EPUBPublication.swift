import CryptoKit
import Foundation

enum EPUBPublication {
    private struct Package {
        var title = ""
        var version = ""
        var items: [String: Item] = [:]
        var spine: [String] = []
    }

    private struct Item {
        let path: String
        let mime: String
    }

    private static let raster = Set(["image/png", "image/jpeg", "image/gif", "image/webp"])
    private static let fonts = Set(["font/woff", "font/woff2", "application/font-woff"])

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
        let zip = try BoundedZIP(bytes: data, expandedLimit: PublicationBytes.archiveLimit, entryLimit: 5_000) { raw in
            let name = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            guard PublicationPath.isSafe(name) else { throw PublicationError.unsafePath }
            guard name == raw else { return nil }
            switch (name as NSString).pathExtension.lowercased() {
            case "jpg", "jpeg", "png", "gif", "webp": return PublicationBytes.imageLimit
            case "opf", "xhtml", "html", "htm": return 2 * 1_024 * 1_024
            case "xml", "css": return 512 * 1_024
            case "woff", "woff2": return 4 * 1_024 * 1_024
            default: return name == "mimetype" ? 32 : nil
            }
        }
        guard try zip.read("mimetype") == Data("application/epub+zip".utf8) else { throw PublicationError.invalidEPUB }

        let skipFonts = try checkEncryption(zip)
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
        guard !package.spine.isEmpty else { throw PublicationError.noChapters }
        guard package.spine.count <= 2_000, package.items.count <= 5_000 else { throw PublicationError.tooLarge }
        let chapters = package.spine.compactMap { package.items[$0] }.filter { $0.mime == "application/xhtml+xml" || $0.mime == "text/html" }
        guard !chapters.isEmpty else { throw PublicationError.noChapters }

        var assets: [String: PublicationAsset] = [:]
        for item in package.items.values where assets[item.path] == nil && zip.contains(item.path) {
            if raster.contains(item.mime), let data = try? zip.read(item.path, limit: PublicationBytes.imageLimit),
               let image = PublicationImage(data), image.mime == item.mime {
                assets[item.path] = PublicationAsset(data: data, mimeType: item.mime)
            } else if item.mime == "text/css", let data = try? zip.read(item.path, limit: 512 * 1_024),
                      String(data: data, encoding: .utf8) != nil {
                assets[item.path] = PublicationAsset(data: data, mimeType: item.mime)
            } else if !skipFonts, fonts.contains(item.mime), let data = try? zip.read(item.path, limit: 4 * 1_024 * 1_024),
                      data.starts(with: Data("wOFF".utf8)) || data.starts(with: Data("wOF2".utf8)) {
                assets[item.path] = PublicationAsset(data: data, mimeType: item.mime)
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

    private static func checkEncryption(_ zip: BoundedZIP) throws -> Bool {
        guard zip.contains("META-INF/encryption.xml") else { return false }
        let parser = PublicationXML()
        var algorithms: [String] = []
        parser.open = { name, attrs, _ in
            if name == "encryptionmethod" { algorithms.append(attrs["Algorithm"] ?? "") }
        }
        try parser.read(zip.read("META-INF/encryption.xml"))
        let obfuscation = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
        guard !algorithms.isEmpty, algorithms.allSatisfy(obfuscation.contains) else { throw PublicationError.protectedEPUB }
        return true
    }

    private static func parsePackage(_ data: Data, path: String) throws -> Package {
        let parser = PublicationXML()
        var package = Package()
        var stack: [String] = []
        var titleDepth: Int?
        parser.open = { name, attrs, depth in
            let parent = stack.last
            stack.append(name)
            if depth == 1, name == "package" { package.version = attrs["version"] ?? "" }
            if name == "title", parent == "metadata", package.title.isEmpty { titleDepth = depth }
            if name == "item", parent == "manifest", let id = attrs["id"], let href = attrs["href"],
               let mime = attrs["media-type"], let target = PublicationPath.resolve(href, from: path), target.fragment == nil {
                if package.items[id] == nil { package.items[id] = Item(path: target.path, mime: mime.lowercased()) }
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

    private static let tags = Set([
        "p", "div", "span", "section", "article", "aside", "main", "header", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "pre", "code", "kbd", "samp", "em", "strong", "b", "i", "u", "s", "del", "ins", "small", "sub", "sup",
        "abbr", "cite", "q", "mark", "ruby", "rb", "rt", "rp", "figure", "figcaption", "ol", "ul", "li", "dl", "dt", "dd",
        "table", "caption", "thead", "tbody", "tfoot", "tr", "th", "td", "a", "img", "br", "hr"
    ])
    private static let voidTags = Set(["img", "br", "hr"])
    private static let drop = Set(["script", "iframe", "frame", "object", "embed", "svg", "math", "audio", "video", "form", "template", "style"])
    private static let textAttributes = Set(["id", "class", "lang", "dir", "title", "alt", "colspan", "rowspan", "width", "height", "style"])

    private static func chapter(_ bytes: Data, at path: String, title: String,
                                navigable: Set<String>, media: [String: String]) throws -> PublicationAsset {
        let parser = PublicationXML()
        var body: [String] = []
        var head: [String] = []
        var bodyDepth: Int?
        var cut: Int?
        func destination(_ value: String?) -> (path: String, fragment: String?)? {
            value.flatMap { PublicationPath.resolve($0, from: path) }
        }
        parser.open = { name, attrs, depth in
            if name == "body", bodyDepth == nil { bodyDepth = depth; return }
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
                if let value = attrs[key], value.utf8.count <= 4_096 { markup += " \(key)=\"\(ReaderHTML.escape(value))\"" }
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
            if cut == depth { cut = nil; return }
            guard cut == nil, let root = bodyDepth else { return }
            if root == depth { bodyDepth = nil; return }
            if tags.contains(name), !voidTags.contains(name) { body.append("</\(name)>") }
        }
        parser.text = { value in
            if bodyDepth != nil, cut == nil { body.append(ReaderHTML.escape(value)) }
        }
        try parser.read(bytes, html: true)
        guard !body.isEmpty else { throw PublicationError.invalidEPUB }
        return LocalPublication.html(title: title, head: head.joined(), body: body.joined())
    }
}
