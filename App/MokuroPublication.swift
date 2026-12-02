import Foundation

struct MokuroPublication {
    static let jsonLimit = 8 * 1_024 * 1_024

    private struct Volume: Decodable {
        let title: String?
        let pages: [Page]
    }

    private struct Page: Decodable {
        let imgPath: String
        let imgWidth: Int
        let imgHeight: Int
        let blocks: [Block]

        private enum CodingKeys: String, CodingKey {
            case imgPath = "img_path", imgWidth = "img_width", imgHeight = "img_height", blocks
        }
    }

    private struct Block: Decodable {
        let box: [Double]
        let vertical: Bool
        let fontSize: Double?
        let lines: [String]

        private enum CodingKeys: String, CodingKey {
            case box, vertical, fontSize = "font_size", lines
        }
    }

    static func descriptor(at url: URL) throws -> Data {
        try PublicationBytes.coordinated(url) { try PublicationBytes.read($0, limit: jsonLimit) }
    }

    static func open(folder url: URL, descriptor: Data? = nil, name: String? = nil) throws -> LocalPublication {
        let access = try ReaderFile(url)
        defer { withExtendedLifetime(access) {} }
        let (root, jsonFile): (URL, URL?) = try access.coordinated { root in
            guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw PublicationError.unreadable
            }
            if descriptor != nil, name != nil { return (root, nil) }
            guard let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { throw PublicationError.unreadable }
            var jsonFile: URL?
            for (index, entry) in entries.enumerated() {
                guard index < 4_000 else { throw PublicationError.tooLarge }
                guard let entry = entry as? URL, entry.pathExtension.lowercased() == "mokuro" else { continue }
                guard jsonFile == nil, let safe = try PublicationPath.file(entry.lastPathComponent, under: root) else {
                    throw PublicationError.invalidMokuro
                }
                jsonFile = safe
            }
            guard let jsonFile else { throw PublicationError.unsupported }
            return (root, jsonFile)
        }
        if let descriptor, let name { return try render(descriptor, name: name, folder: root) }
        guard let jsonFile else { throw PublicationError.unsupported }
        let bytes = try Self.descriptor(at: jsonFile)
        return try render(bytes, name: jsonFile.deletingPathExtension().lastPathComponent, folder: root)
    }

    static func render(_ data: Data, name: String, folder: URL) throws -> LocalPublication {
        guard data.count <= jsonLimit else { throw PublicationError.tooLarge }
        let volume: Volume
        do {
            _ = try PackJSON.object(data, limit: jsonLimit)
            volume = try JSONDecoder().decode(Volume.self, from: data)
        } catch { throw PublicationError.invalidMokuro }
        guard !volume.pages.isEmpty, volume.pages.count <= 600 else { throw PublicationError.invalidMokuro }
        let suppliedTitle = volume.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = String((suppliedTitle.isEmpty ? name : suppliedTitle).prefix(200))
        var assets: [String: PublicationAsset] = [:]
        var pages: [String] = []
        var total = 0
        var totalBlocks = 0
        for (index, page) in volume.pages.enumerated() {
            guard (1...8_192).contains(page.imgWidth), (1...8_192).contains(page.imgHeight),
                  page.imgWidth * page.imgHeight <= 32_000_000, page.blocks.count <= 256 else {
                throw PublicationError.invalidMokuro
            }
            totalBlocks += page.blocks.count
            guard totalBlocks <= 20_000 else { throw PublicationError.tooLarge }
            let path = page.imgPath.replacingOccurrences(of: "\\", with: "/")
            guard PublicationPath.isSafe(path) else { throw PublicationError.unsafePath }
            var imageURL = try PublicationPath.file(path, under: folder)
            if imageURL == nil, PublicationPath.isSafe(name), !name.contains("/") {
                imageURL = try PublicationPath.file(name + "/" + path, under: folder)
            }
            guard let imageURL else { throw PublicationError.missingImage(path) }
            let bytes = try PublicationBytes.coordinated(imageURL) {
                try PublicationBytes.read($0, limit: PublicationBytes.imageLimit)
            }
            guard let image = PublicationImage(bytes) else { throw PublicationError.mismatchedImage(path) }
            let expectedRatio = Double(page.imgWidth) / Double(page.imgHeight)
            guard abs(Double(image.width) / Double(image.height) / expectedRatio - 1) <= 0.01 else {
                throw PublicationError.mismatchedImage(path)
            }
            let imageName = "manga/image-\(index + 1)"
            let pageName = "manga/page-\(index + 1).html"
            guard let imageAddress = PublicationPath.url(imageName) else { throw PublicationError.invalidMokuro }
            let markup = try html(page, image: imageAddress, number: index + 1)
            let document = LocalPublication.html(title: title, head: style, body: markup)
            total += bytes.count + document.data.count
            guard total <= PublicationBytes.archiveLimit else { throw PublicationError.tooLarge }

            assets[imageName] = PublicationAsset(data: bytes, mimeType: image.mime)
            assets[pageName] = document
            pages.append(pageName)
        }
        return LocalPublication(title: title, pages: pages, assets: assets, containsOCRText: true)
    }

    private static let style = """
        <style>
        body { padding: 0; margin: 0 auto; }
        .manga-page { position: relative; container-type: inline-size; }
        .manga-page img { width: 100%; display: block; pointer-events: none; }
        .ocr { position: absolute; line-height: 1.1; color: transparent; overflow: hidden;
               user-select: text; -webkit-user-select: text; -webkit-touch-callout: none; }
        .ocr.vertical { writing-mode: vertical-rl; text-orientation: upright; }
        .ocr-line { display: block; white-space: pre; }
        .ocr::selection, .ocr *::selection { background: rgba(64, 147, 255, .45); color: transparent; }
        </style>
        """

    private static func html(_ page: Page, image: URL, number: Int) throws -> String {
        let width = Double(page.imgWidth), height = Double(page.imgHeight)
        var elements = ["<div class=\"manga-page\"><img src=\"\(ReaderHTML.escape(image.absoluteString))\" alt=\"Manga page \(number)\" width=\"\(page.imgWidth)\" height=\"\(page.imgHeight)\">"]
        for block in page.blocks {
            guard block.box.count == 4, block.box.allSatisfy(\.isFinite), block.lines.count <= 64,
                  block.lines.allSatisfy({ $0.utf8.count <= 2_048 }) else { throw PublicationError.invalidMokuro }
            guard !block.lines.isEmpty else { continue }
            let x = min(width, max(0, block.box[0])), y = min(height, max(0, block.box[1]))
            let endX = min(width, max(0, block.box[2])), endY = min(height, max(0, block.box[3]))
            guard endX > x, endY > y else { continue }
            let crossAxis = block.vertical ? endX - x : endY - y
            let fallback = crossAxis / Double(block.lines.count) * 0.88
            let size = block.fontSize ?? fallback
            guard size.isFinite, size > 0 else { throw PublicationError.invalidMokuro }
            let font = min(size, crossAxis) / width * 100
            let direction = block.vertical ? " vertical" : ""
            elements.append("<div class=\"ocr\(direction)\" style=\"left:\(x/width*100)%;top:\(y/height*100)%;width:\((endX-x)/width*100)%;height:\((endY-y)/height*100)%;font-size:\(font)cqw\">")
            for line in block.lines {
                elements.append("<span class=\"ocr-line\">\(ReaderHTML.escape(line))</span>")
            }
            elements.append("</div>")
        }
        elements.append("</div>")
        return elements.joined()
    }
}

actor PublicationImporter {
    func bookmark(for url: URL) -> Data? { try? PublicationResume.bookmark(for: url) }

    func isDirectory(_ url: URL) throws -> Bool {
        let file = try ReaderFile(url)
        return try file.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    }

    func reopen(_ entry: ReaderLibraryEntry) throws -> LocalPublication {
        let source = try PublicationResume.resolve(entry.source, allowStale: true)
        switch entry.kind {
        case .epub:
            return try epub(source)
        case .mokuroFolder:
            return try mokuro(source)
        case .mokuroFiles:
            guard let companion = entry.companion else { throw PublicationError.unreadable }
            let folder = try PublicationResume.resolve(companion, allowStale: true)
            let descriptor = try mokuroDescriptor(source)
            return try mokuro(folder, descriptor: descriptor, name: source.deletingPathExtension().lastPathComponent)
        case .pdf, .video, .subtitles:
            throw PublicationError.unsupported
        }
    }

    func epub(_ url: URL) throws -> LocalPublication { try EPUBPublication.open(url) }

    func mokuroDescriptor(_ url: URL) throws -> Data { try MokuroPublication.descriptor(at: url) }

    func mokuro(_ folder: URL, descriptor: Data? = nil, name: String? = nil) throws -> LocalPublication {
        try MokuroPublication.open(folder: folder, descriptor: descriptor, name: name)
    }
}
