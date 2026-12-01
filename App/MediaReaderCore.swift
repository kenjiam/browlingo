import Foundation
import NaturalLanguage

enum MediaReaderError: LocalizedError {
    case invalidFile, fileTooLarge, unreadablePDF, invalidSubtitles, noText, invalidMediaURL, invalidYouTubeURL

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a readable file from Files."
        case .fileTooLarge: "This file or page exceeds the reader’s size limits."
        case .unreadablePDF: "This PDF is empty, locked, or unreadable."
        case .invalidSubtitles: "No readable subtitles were found. Choose a UTF-8 SRT or WebVTT file."
        case .noText: "No readable words were found on this page."
        case .invalidMediaURL: "Enter a direct HTTPS video or HLS address without credentials."
        case .invalidYouTubeURL: "Enter a YouTube video link."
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
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { file in
            result = Result {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: limit + 1) ?? Data()
                guard data.count <= limit else { throw MediaReaderError.fileTooLarge }
                return data
            }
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
                              japanese: JapaneseTapContext? = nil) -> LookupRequest {
        LookupRequest(candidates: candidates(in: text, words: words, at: index), upperHalf: true,
                      japanese: japanese ?? japaneseContext(in: text, at: words[index].range.lowerBound))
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
              let url = try? BrowserAddress.explicitPageURL(value), url.scheme?.lowercased() == "https" else {
            throw MediaReaderError.invalidMediaURL
        }
        return url
    }

    static func youtube(_ input: String) throws -> URL {
        guard let url = try? https(input),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), components.port == nil || components.port == 443 else {
            throw MediaReaderError.invalidYouTubeURL
        }
        let path = url.pathComponents.dropFirst()
        let id: String?
        if host == "youtu.be", path.count == 1 {
            id = path.first
        } else if ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(host) {
            if components.path == "/watch" {
                id = components.queryItems?.first { $0.name == "v" }?.value
            } else if path.count == 2 && ["shorts", "live"].contains(path.first ?? "") {
                id = path.last
            } else { id = nil }
        } else { id = nil }
        guard let id, id.utf8.count == 11,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 }),
              let canonical = URL(string: "https://www.youtube.com/watch?v=\(id)") else {
            throw MediaReaderError.invalidYouTubeURL
        }
        return canonical
    }
}
