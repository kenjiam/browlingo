import Foundation
import NaturalLanguage
import Observation

enum ReaderDirection: String, CaseIterable, Codable, Identifiable {
    case leftToRight, rightToLeft

    static let preferenceKey = "reader.defaultDirection"
    static var appDefault: Self { UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .leftToRight }
    var id: Self { self }
    var reversed: Bool { self == .rightToLeft }
    var nextIcon: String { reversed ? "chevron.left" : "chevron.right" }
    var previousIcon: String { reversed ? "chevron.right" : "chevron.left" }
}

struct ReaderLibraryEntry: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case pdf, epub, mokuroFolder, mokuroFiles, video, subtitles
    }

    let id: UUID
    let kind: Kind
    var title: String
    var source: Data
    var companion: Data?
    var direction: ReaderDirection?
    var page = 0
    var pagePath: String?
    var epubPosition: EPUBReadingPosition?
    var pdfPosition: PDFReadingPosition?
    var openedAt = Date()

    func position(in pages: [String]) -> Int {
        if pages.indices.contains(page), pages[page] == pagePath { return page }
        return pagePath.flatMap { pages.firstIndex(of: $0) } ?? 0
    }
}

struct PDFReadingPosition: Codable, Equatable, Sendable {
    let digest: Data
    let x: Double
    let y: Double
    let scaleRelativeToFit: Double

    var point: CGPoint { CGPoint(x: x, y: y) }

    func matches(_ digest: Data, in crop: CGRect) -> Bool {
        guard self.digest == digest, !crop.isEmpty, !crop.isInfinite,
              x.isFinite, y.isFinite, (0.125...32).contains(scaleRelativeToFit) else { return false }
        // PDFKit's destination can be just outside the crop when the page is centered.
        let margin = max(crop.width, crop.height)
        return crop.insetBy(dx: -margin, dy: -margin).contains(point)
    }
}

struct EPUBReadingPosition: Codable, Equatable, Sendable {
    struct TextLocation: Codable, Equatable, Sendable {
        let nodePath: [Int]
        let offset: Int
        let lineTop: Int

        var isValid: Bool {
            (1...64).contains(nodePath.count) && nodePath.allSatisfy { (0..<2_097_152).contains($0) } &&
                (0..<2_097_152).contains(offset) && (-256...256).contains(lineTop)
        }
    }

    var version = 1
    let digest: Data
    let text: TextLocation

    func matches(_ digest: Data) -> Bool {
        version == 1 && self.digest == digest && text.isValid
    }
}

enum EPUBPositionChange {
    case chapter
    case text(EPUBReadingPosition?)
}

@MainActor
struct EPUBPositionWriter {
    fileprivate let commit: (Int, String, EPUBPositionChange, Bool) -> Void

    func save(page: Int, path: String, change: EPUBPositionChange, userInitiated: Bool) {
        commit(page, path, change, userInitiated)
    }
}

@MainActor
@Observable
final class ReaderCatalogOwner {
    private(set) var generation = UUID()
    @ObservationIgnored private weak var current: ReaderLibrary?

    private struct EPUBRow: Hashable {
        let directory: URL
        let id: ReaderLibraryEntry.ID
    }

    private final class EPUBWriteOrder {
        var nextSession: UInt64 = 0
        var lastUserCommit: UInt64?
    }

    private struct WeakEPUBWriteOrder {
        weak var value: EPUBWriteOrder?
    }

    @ObservationIgnored private var epubWriteOrders: [EPUBRow: WeakEPUBWriteOrder] = [:]

    func epubPositionWriter(for id: ReaderLibraryEntry.ID, in catalog: ReaderLibrary,
                            digest: Data) -> EPUBPositionWriter? {
        guard let entry = catalog.entries.first(where: { $0.id == id && $0.kind == .epub }) else { return nil }
        // Different EPUB digests can write to the same catalog record. The bookmark
        // still guards each write and the digest validates text anchors.
        let row = EPUBRow(directory: catalog.directory, id: id)
        let source = entry.source
        epubWriteOrders = epubWriteOrders.filter { $0.value.value != nil }
        let order = epubWriteOrders[row]?.value ?? EPUBWriteOrder()
        epubWriteOrders[row] = WeakEPUBWriteOrder(value: order)
        order.nextSession += 1
        let session = order.nextSession
        return EPUBPositionWriter { page, path, change, userInitiated in
            // Passive saves cannot displace a reading position committed by another reader.
            if let committed = order.lastUserCommit,
               committed > session || (committed != session && !userInitiated) { return }
            let target = self.current.flatMap { $0.directory == row.directory ? $0 : nil } ?? catalog
            if target.saveEPUBPosition(id: id, source: source, digest: digest, page: page, path: path, change: change),
               userInitiated {
                order.lastUserCommit = session
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private(set) var fixtureEPUBOrderReceipt = ""
    @ObservationIgnored private var fixtureEPUBOrderStages: Set<String> = []

    private static let fixtureEPUBOrderEnabled: Bool = {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("--ui-testing"),
              let trace = process.environment["BROWLINGO_TEST_EPUB_ORDERING"], UUID(uuidString: trace) != nil else { return false }
        return trace == process.environment["BROWLINGO_TEST_LIBRARY"]
    }()

    func needsFixtureEPUBOrderCheck(book: LocalPublication, page: Int, reopened: Bool) -> Bool {
        guard Self.fixtureEPUBOrderEnabled, page == 1, book.pages.indices.contains(page),
              !fixtureEPUBOrderStages.contains(reopened ? "reopen" : "chapter") else { return false }
        return book.epubDigest?.map({ String(format: "%02x", $0) }).joined() ==
            "c77d4af72c1c561a34da7e77106ef9b694e1796077bbca8bba2a10534f1e0196"
    }

    func checkFixtureEPUBOrder(book: LocalPublication, reopened: Bool,
                               userInitiated: Bool, nativeChapterChanged: Bool) {
        guard let digest = book.epubDigest else { return }
        let stage = reopened ? "reopen" : "chapter"
        guard fixtureEPUBOrderStages.insert(stage).inserted else { return }
        let outcome: String
        if reopened ? userInitiated : (!userInitiated || !nativeChapterChanged) {
            outcome = "native-classification-unconfirmed"
        } else {
            outcome = (try? Self.replayFixtureEPUBOrder(book: book, digest: digest, userInitiated: userInitiated))
                ?? "sandbox-replay-failed"
        }
        fixtureEPUBOrderReceipt += "\(stage)=\(outcome) "
    }

    private static func replayFixtureEPUBOrder(book: LocalPublication, digest: Data,
                                               userInitiated: Bool) throws -> String {
        // Run the callback ordering synchronously in a disposable catalog. The normal UI
        // fixture keeps its actual position, and no animation or callback delay is injected.
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = folder.appending(path: "Fixture-order.plist")
        let order = ReaderCatalogOwner()
        let original = ReaderLibrary(resumeFile: resume)
        let entry = original.open(.epub, title: "Fixture", source: Data([1]))
        guard let delayed = order.epubPositionWriter(for: entry.id, in: original, digest: digest) else {
            throw MediaReaderError.unavailable
        }
        let reopened = ReaderLibrary(resumeFile: resume)
        order.register(reopened, generation: order.generation)
        guard let newer = order.epubPositionWriter(for: entry.id, in: reopened, digest: digest) else {
            throw MediaReaderError.unavailable
        }
        newer.save(page: 1, path: book.pages[1], change: .chapter, userInitiated: userInitiated)
        let before = ReaderLibrary(resumeFile: resume).entries.first
        guard before?.pagePath == book.pages[1] else { throw MediaReaderError.unavailable }
        let anchor = EPUBReadingPosition(digest: digest, text: .init(nodePath: [0], offset: 4, lineTop: 0))
        delayed.save(page: 0, path: book.pages[0], change: .text(anchor), userInitiated: true)
        let after = ReaderLibrary(resumeFile: resume).entries.first
        if after == before { return "blocked" }
        if after?.pagePath == book.pages[0], after?.epubPosition == anchor { return "accepted" }
        return "unexpected-record"
    }
    #endif

    func invalidate() {
        current = nil
        generation = UUID()
    }

    func register(_ catalog: ReaderLibrary, generation: UUID) {
        guard generation == self.generation else { return }
        current = catalog
    }

    func checkCurrent(_ catalog: ReaderLibrary) throws {
        try Task.checkCancellation()
        guard current === catalog else { throw CancellationError() }
    }
}

@MainActor
@Observable
final class ReaderLibrary {
    typealias Entry = ReaderLibraryEntry

    fileprivate let directory: URL
    private(set) var entries: [Entry] = []
    private(set) var issue: String?

    init(resumeFile: URL) {
        directory = resumeFile.deletingPathExtension().appendingPathExtension("media")
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            entries = files.compactMap(Self.readEntry).sorted { $0.openedAt > $1.openedAt }
        }
        // Keep the old file available to older app versions. Import it once when upgrading.
        let migration = directory.appending(path: ".legacy-imported")
        if !FileManager.default.fileExists(atPath: migration.path), let resume = PublicationResume.load(from: resumeFile) {
            let kind: Entry.Kind = switch resume.kind {
            case .epub: .epub
            case .mokuroFolder: .mokuroFolder
            case .mokuroFiles: .mokuroFiles
            }
            var entry = Entry(id: UUID(), kind: kind, title: resume.title, source: resume.source,
                              companion: resume.images, page: resume.index, pagePath: resume.path)
            entry.openedAt = .distantPast
            if entries.contains(where: { matches($0, kind: kind, source: resume.source, companion: resume.images) })
                || save(entry) {
                do { try Data().write(to: migration, options: .atomic) }
                catch { issue = error.localizedDescription }
            }
        }
    }

    func open(_ kind: Entry.Kind, title: String, source: Data, companion: Data? = nil) -> Entry {
        var entry = entries.first { matches($0, kind: kind, source: source, companion: companion) }
            ?? Entry(id: UUID(), kind: kind, title: title, source: source, companion: companion)
        entry.title = String(decoding: title.utf8.prefix(2_000), as: UTF8.self)
        entry.source = source
        entry.openedAt = Date()
        if kind != .video || companion != nil { entry.companion = companion }
        save(entry)
        return entry
    }

    func update(_ id: Entry.ID, _ change: (inout Entry) -> Void) {
        guard var entry = entries.first(where: { $0.id == id }) else { return }
        let previous = entry
        change(&entry)
        if entry != previous { save(entry) }
    }

    func reopenedEPUBEntry(_ snapshot: Entry, digest: Data?) throws -> Entry {
        // Import used the snapshot's bookmark. A replacement needs its own import.
        guard var current = entries.first(where: { $0.id == snapshot.id }),
              current.kind == .epub, current.source == snapshot.source else { throw MediaReaderError.unavailable }
        if let position = current.epubPosition, digest.map(position.matches) != true {
            current.epubPosition = nil
        }
        return current
    }

    func opened(_ entry: Entry) {
        update(entry.id) {
            $0.openedAt = Date()
            if let refreshed = Self.refresh($0.source) { $0.source = refreshed }
            if let companion = $0.companion, let refreshed = Self.refresh(companion) { $0.companion = refreshed }
        }
    }

    fileprivate func saveEPUBPosition(id: Entry.ID, source: Data, digest: Data, page: Int, path: String,
                                     change: EPUBPositionChange) -> Bool {
        // Merge with the record on disk, since a previous reader may hold a retired catalog.
        guard var entry = Self.readEntry(directory.appending(path: "\(id.uuidString).plist")),
              entry.kind == .epub, entry.source == source else { return false }
        let previous = entry
        switch change {
        case .chapter:
            if entry.pagePath != path { entry.epubPosition = nil }
        case .text(let position):
            guard position == nil || position?.matches(digest) == true else { return false }
            entry.epubPosition = position
        }
        entry.page = page
        entry.pagePath = path
        return entry != previous && save(entry)
    }

    private static func readEntry(_ file: URL) -> Entry? {
        guard file.pathExtension == "plist",
              let data = try? PublicationBytes.read(file, limit: 160 * 1_024),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.id.uuidString == file.deletingPathExtension().lastPathComponent,
              valid(entry) else { return nil }
        return entry
    }

    private func matches(_ entry: Entry, kind: Entry.Kind, source: Data, companion: Data?) -> Bool {
        guard entry.kind == kind, Self.sameFile(entry.source, source) else { return false }
        guard kind == .mokuroFiles else { return true }
        guard let existing = entry.companion, let companion else { return false }
        return Self.sameFile(existing, companion)
    }

    private static func sameFile(_ first: Data, _ second: Data) -> Bool {
        if first == second { return true }
        guard let a = try? PublicationResume.resolve(first, allowStale: true),
              let b = try? PublicationResume.resolve(second, allowStale: true) else { return false }
        return a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func refresh(_ bookmark: Data) -> Data? {
        guard (try? PublicationResume.resolve(bookmark)) == nil,
              let current = try? PublicationResume.resolve(bookmark, allowStale: true) else { return nil }
        return try? PublicationResume.bookmark(for: current)
    }

    private static func valid(_ entry: Entry) -> Bool {
        let bookmarkLimit = 64 * 1_024
        return !entry.source.isEmpty && entry.source.count <= bookmarkLimit &&
            (entry.companion.map { !$0.isEmpty && $0.count <= bookmarkLimit } ?? true) &&
            (entry.kind != .mokuroFiles || entry.companion != nil) &&
            (entry.companion == nil || entry.kind == .mokuroFiles || entry.kind == .video) &&
            entry.title.utf8.count <= 2_048 && (0..<2_000).contains(entry.page) &&
            (entry.pagePath.map(PublicationPath.isSafe) ?? true)
    }

    @discardableResult
    private func save(_ entry: Entry) -> Bool {
        do {
            guard Self.valid(entry) else { throw MediaReaderError.invalidFile }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(entry)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(path: "\(entry.id.uuidString).plist"), options: .atomic)
            entries.removeAll { $0.id == entry.id }
            entries.append(entry)
            entries.sort { $0.openedAt > $1.openedAt }
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    func clearIssue() { issue = nil }
}

enum MediaReaderError: LocalizedError {
    case invalidFile, fileTooLarge, unreadablePDF, invalidSubtitles, noText, invalidMediaURL, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a readable file from Files."
        case .fileTooLarge: "This file or page exceeds the reader’s size limits."
        case .unreadablePDF: "This PDF is empty, locked, or unreadable."
        case .invalidSubtitles: "No readable subtitles were found. Choose a UTF-8 SRT or WebVTT file."
        case .noText: "No readable words were found on this page."
        case .invalidMediaURL: "Enter a direct HTTPS video or HLS address without credentials."
        case .unavailable: "This file is unavailable. Check its location or download it in Files, then choose it again."
        }
    }
}

// Keep the Files access grant alive until the platform reader or worker is finished.
final class ReaderFile: @unchecked Sendable {
    let url: URL
    private let hasScope: Bool

    init(_ url: URL) throws {
        guard url.isFileURL else { throw MediaReaderError.invalidFile }
        self.url = url
        hasScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasScope { url.stopAccessingSecurityScopedResource() }
    }

    func read(upTo limit: Int) throws -> Data {
        try coordinated { file in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw MediaReaderError.fileTooLarge }
            return data
        }
    }

    func coordinated<T>(_ read: (URL) throws -> T) throws -> T {
        let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        if status == .notDownloaded {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { file in
            result = Result { try read(file) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw MediaReaderError.invalidFile }
        return try result.get()
    }
}

struct MediaWord {
    let range: Range<String.Index>
    let term: String
}

enum MediaLexicon {
    private static let japaneseRun = try? NSRegularExpression(
        pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\x{3099}\x{309a}\x{30fc}\x{3005}\x{303b}\x{fe00}-\x{fe0f}\x{e0100}-\x{e01ef}]+"#
    )

    static func key(_ term: String) -> String {
        term.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func words(in text: String, limit: Int = 600) -> [MediaWord] {
        guard !text.isEmpty, limit > 0 else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var words: [MediaWord] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let term = String(text[range])
            if term.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }), term.utf8.count <= 512 {
                words.append(MediaWord(range: range, term: term))
            }
            return words.count < limit
        }
        return words
    }

    static func lookupRequest(in text: String, words: [MediaWord], at index: Int,
                              japanese: JapaneseTapContext? = nil, upperHalf: Bool = true,
                              dictionaryInput: DictionaryInput? = nil, studyContext: StudyContext? = nil) -> LookupRequest {
        LookupRequest(candidates: candidates(in: text, words: words, at: index), upperHalf: upperHalf,
                      japanese: japanese ?? japaneseContext(in: text, at: words[index].range.lowerBound),
                      sourceWord: words[index].term, dictionaryInput: dictionaryInput, studyContext: studyContext)
    }

    static func japaneseContext(in text: String, utf16Offset: Int) -> JapaneseTapContext? {
        guard utf16Offset >= 0,
              let position = text.utf16.index(text.utf16.startIndex, offsetBy: utf16Offset, limitedBy: text.utf16.endIndex),
              let hit = String.Index(position, within: text), hit < text.endIndex else { return nil }
        return japaneseContext(in: text, at: hit)
    }

    private static func japaneseContext(in text: String, at hit: String.Index) -> JapaneseTapContext? {
        let start = text.index(hit, offsetBy: -12, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(hit, offsetBy: 13, limitedBy: text.endIndex) ?? text.endIndex
        let window = String(text[start..<end])
        let range = NSRange(location: 0, length: window.utf16.count)
        guard range.length <= 64 else { return nil }
        let offset = text[start..<hit].utf16.count
        guard let match = japaneseRun?.matches(in: window, range: range)
            .first(where: { NSLocationInRange(offset, $0.range) }),
              let run = Range(match.range, in: window) else { return nil }
        return JapaneseTapContext(text: String(window[run]), offset: offset - match.range.location)
    }

    private static func candidates(in text: String, words: [MediaWord], at index: Int) -> [String] {
        let word = words[index]
        guard word.term.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil else {
            return [word.term]
        }
        // Offer adjacent Japanese/CJK tokens from the tapped word, longest first.
        var result = [word.term]
        var end = word.range.upperBound
        for next in words.dropFirst(index + 1).prefix(5) {
            guard next.range.lowerBound == end,
                  next.term.range(of: #"^[\p{Han}\p{Hiragana}\p{Katakana}ー]+$"#, options: .regularExpression) != nil else { break }
            let phrase = String(text[word.range.lowerBound..<next.range.upperBound])
            guard phrase.count <= 16 else { break }
            result.append(phrase)
            end = next.range.upperBound
        }
        return Array(result.reversed())
    }

    static func statuses(_ vocabulary: PageVocabulary) -> [String: WordStudyStatus] {
        func rank(_ status: WordStudyStatus) -> Int { WordStudyStatus.allCases.firstIndex(of: status) ?? 0 }
        return Dictionary(vocabulary.entries.map { (key($0.term), $0.status) }, uniquingKeysWith: {
            rank($0) >= rank($1) ? $0 : $1
        })
    }
}

struct SubtitleCue: Identifiable, Equatable, Sendable {
    let id: Int
    let start: Int?
    let end: Int?
    let text: String

    var timeLabel: String {
        guard let start else { return "Line \(id + 1)" }
        return start >= 3_600_000
            ? String(format: "%d:%02d:%02d", start / 3_600_000, (start / 60_000) % 60, (start / 1_000) % 60)
            : String(format: "%d:%02d", start / 60_000, (start / 1_000) % 60)
    }
}

struct SubtitleTrack: Sendable {
    static let maxBytes = 2_097_152
    static let maxCues = 5_000

    let cues: [SubtitleCue]
    let skipped: Int
    private let prefixEnds: [Int]

    init(data: Data, plainTranscript: Bool = false) throws {
        guard data.count <= Self.maxBytes else { throw MediaReaderError.fileTooLarge }
        guard var text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw MediaReaderError.invalidSubtitles
        }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var found: [SubtitleCue] = []
        var invalid = 0
        if plainTranscript {
            for line in text.split(separator: "\n") {
                let line = line.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                guard found.count < Self.maxCues else { throw MediaReaderError.fileTooLarge }
                // Long plain-text lines are split for a bounded tappable layout.
                var remaining = line[...]
                while !remaining.isEmpty {
                    guard found.count < Self.maxCues else { throw MediaReaderError.fileTooLarge }
                    let prefix = remaining.prefix(800)
                    found.append(SubtitleCue(id: found.count, start: nil, end: nil, text: String(prefix)))
                    remaining = remaining.dropFirst(prefix.count)
                }
            }
        } else {
            var block: [Substring] = []
            var isHeader = true
            func appendBlock() throws {
                defer { block.removeAll(keepingCapacity: true); isHeader = false }
                guard let first = block.first else { return }
                let marker = first.split(whereSeparator: \.isWhitespace).first
                if (isHeader && marker == "WEBVTT") || marker == "NOTE" || marker == "STYLE" || marker == "REGION" { return }
                let timingIndex = first.contains("-->") ? 0 : 1
                guard timingIndex + 1 < block.count,
                      let interval = Self.interval(block[timingIndex]) else { invalid += 1; return }
                let payload = block.dropFirst(timingIndex + 1).joined(separator: "\n")
                guard payload.utf16.count <= 2_048 else { invalid += 1; return }
                let line = Self.plainCue(payload)
                guard !line.isEmpty else { invalid += 1; return }
                guard found.count < Self.maxCues else { throw MediaReaderError.fileTooLarge }
                found.append(SubtitleCue(id: found.count, start: interval.0, end: interval.1, text: line))
            }
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.allSatisfy(\.isWhitespace) {
                    if !block.isEmpty { try appendBlock() }
                } else {
                    block.append(line)
                }
            }
            if !block.isEmpty { try appendBlock() }
            found.sort { (lhs, rhs) in
                if lhs.start == rhs.start { return lhs.id < rhs.id }
                return (lhs.start ?? 0) < (rhs.start ?? 0)
            }
        }
        guard !found.isEmpty else { throw MediaReaderError.invalidSubtitles }
        cues = found
        skipped = invalid
        var latest = 0
        prefixEnds = found.map {
            latest = max(latest, $0.end ?? 0)
            return latest
        }
    }

    func active(at seconds: Double) -> [SubtitleCue] {
        guard seconds.isFinite, seconds >= 0, seconds < 360_000, cues.first?.start != nil else { return [] }
        let time = Int(seconds * 1_000)
        var low = 0
        var high = cues.count
        while low < high {
            let middle = low + (high - low) / 2
            if (cues[middle].start ?? 0) <= time { low = middle + 1 } else { high = middle }
        }
        var result: [SubtitleCue] = []
        var index = low
        while index > 0, prefixEnds[index - 1] > time, result.count < 4 {
            index -= 1
            if (cues[index].end ?? 0) > time { result.append(cues[index]) }
        }
        return Array(result.reversed())
    }

    private static func interval(_ line: Substring) -> (Int, Int)? {
        let sides = line.components(separatedBy: "-->")
        guard sides.count == 2,
              let start = timestamp(sides[0].trimmingCharacters(in: .whitespaces)),
              let endToken = sides[1].split(whereSeparator: \.isWhitespace).first,
              let end = timestamp(String(endToken)), end > start else { return nil }
        return (start, end)
    }

    private static func timestamp(_ value: String) -> Int? {
        let fraction = value.replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        let clock = fraction.first?.split(separator: ":", omittingEmptySubsequences: false) ?? []
        func digits(_ part: Substring, length: Int) -> Int? {
            guard part.utf8.count == length, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard fraction.count == 2, let millis = digits(fraction[1], length: 3),
              (2...3).contains(clock.count), let minutes = digits(clock[clock.count - 2], length: 2), minutes < 60,
              let seconds = digits(clock[clock.count - 1], length: 2), seconds < 60,
              let hours = clock.count == 3 ? digits(clock[0], length: 2) : 0 else { return nil }
        return ((hours * 60 + minutes) * 60 + seconds) * 1_000 + millis
    }

    private static func plainCue(_ payload: String) -> String {
        let withoutTags = payload.replacingOccurrences(of: #"<[^>\r\n]{1,160}>"#, with: "", options: .regularExpression)
        // Fixed entity decoding only. The result always goes into SwiftUI as literal text.
        return withoutTags.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ReaderMediaURL {
    static func https(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 8_192, !value.containsControlCode, !value.contains(where: \.isWhitespace),
              let url = try? BrowserAddress.explicitPageURL(value), url.scheme?.lowercased() == "https",
              !BrowserController.isProtectedVideoURL(url) else {
            throw MediaReaderError.invalidMediaURL
        }
        return url
    }

}
