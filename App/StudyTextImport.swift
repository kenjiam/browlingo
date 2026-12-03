import CryptoKit
import Foundation

enum StudyTextImportError: LocalizedError, Equatable {
    case fileType, fileSize, encoding, rowLimit, columnLimit, cellLimit
    case invalidHeader(Int), malformedFile(Int), unterminatedQuote(Int), missingColumn, missingFields, mixedNoteTypes, noNotes

    var errorDescription: String? {
        switch self {
        case .fileType: String(localized: "Choose a .txt or .tsv file from Files.")
        case .fileSize: String(localized: "The text file must be 2 MiB or smaller.")
        case .encoding: String(localized: "Save the file as UTF-8 text, without embedded control characters.")
        case .rowLimit: String(localized: "Split the export into files of up to 5,000 rows.")
        case .columnLimit: String(localized: "A text export can have up to 64 columns.")
        case .cellLimit: String(localized: "A text field can have up to 16 KiB of UTF-8 text.")
        case .invalidHeader(let line): String(localized: "Invalid or unsupported text directive on line \(line). Use tab-separated text and distinct, 1-based metadata columns.")
        case .malformedFile(let line): String(localized: "No rows could be read. Check the quoting starting on line \(line).")
        case .unterminatedQuote(let line): String(localized: "A quoted field opened on line \(line) is missing its closing quote. Close the field and try again.")
        case .missingColumn: String(localized: "A metadata directive points to a missing column.")
        case .missingFields: String(localized: "The file needs at least two study columns for the word and definition.")
        case .mixedNoteTypes: String(localized: "Export one note type at a time so Browlingo can map the same fields throughout the file.")
        case .noNotes: String(localized: "Choose fields that contain at least one word and definition.")
        }
    }
}

struct StudyTextImport: Sendable {
    static let fileLimit = 2 * 1_024 * 1_024
    private static let rowLimit = 5_000
    private static let columnLimit = 64
    private static let cellLimit = 16 * 1_024

    enum Metadata: String, CaseIterable, Hashable, Sendable {
        case guid, notetype, deck, tags

        var title: String {
            switch self {
            case .guid: String(localized: "GUID")
            case .notetype: String(localized: "Note type")
            case .deck: String(localized: "Source deck")
            case .tags: String(localized: "Tags")
            }
        }
    }

    struct Mapping: Equatable, Sendable {
        var word: Int
        var definition: Int
        var sentence: Int?
    }

    struct Note: Sendable {
        let key: String
        let word: String
        let definition: String
        let sentence: String
    }

    struct Issue: Identifiable, Sendable {
        let line: Int
        let reason: Reason
        var id: Int { line }

        enum Reason: Equatable, Sendable {
            case quotes, missingRequiredText
        }
    }

    struct Preview: Sendable {
        fileprivate(set) var notes: [Note]
        let issues: [Issue]
    }

    private struct Row: Sendable {
        let line: Int
        var cells: [String]

        subscript(_ column: Int?) -> String {
            guard let column, cells.indices.contains(column) else { return "" }
            return cells[column]
        }
    }

    let columns: [Int]
    let metadata: [Metadata: Int]
    let ignoredHeaderCount: Int
    let html: Bool
    private let rows: [Row]
    private let issues: [Issue]

    var suggestedMapping: Mapping {
        Mapping(word: columns[0], definition: columns[1], sentence: nil)
    }

    static func read(_ url: URL) throws -> Self {
        guard ["txt", "tsv"].contains(url.pathExtension.lowercased()) else { throw StudyTextImportError.fileType }
        do { return try Self(data: ReaderFile(url).read(upTo: fileLimit)) }
        catch MediaReaderError.fileTooLarge { throw StudyTextImportError.fileSize }
    }

    init(data: Data) throws {
        guard data.count <= Self.fileLimit else { throw StudyTextImportError.fileSize }
        guard let text = String(data: data, encoding: .utf8),
              !data.contains(where: { $0 < 32 && ![9, 10, 13].contains($0) }) else {
            throw StudyTextImportError.encoding
        }

        let bytes = Array(text.utf8)
        var cursor = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var line = 1
        var directives: [String: String] = [:]
        var metadata: [Metadata: Int] = [:]
        var ignoredHeaderCount = 0
        while cursor < bytes.count {
            if bytes[cursor] == 10 || bytes[cursor] == 13 {
                Self.consumeNewline(bytes, cursor: &cursor)
                line += 1
                continue
            }
            guard bytes[cursor] == 35 else { break }
            let start = cursor
            while cursor < bytes.count, bytes[cursor] != 10, bytes[cursor] != 13 { cursor += 1 }
            let header = String(decoding: bytes[(start + 1)..<cursor], as: UTF8.self)
            let parts = header.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            let metadataKind = key.hasSuffix(" column") ? Metadata(rawValue: String(key.dropLast(7))) : nil
            if key == "separator" || key == "html" || metadataKind != nil {
                guard parts.count == 2, directives[key] == nil else { throw StudyTextImportError.invalidHeader(line) }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                switch key {
                case "separator":
                    guard value.lowercased() == "tab" || parts[1] == "\t" else {
                        throw StudyTextImportError.invalidHeader(line)
                    }
                case "html":
                    guard ["true", "false"].contains(value.lowercased()) else {
                        throw StudyTextImportError.invalidHeader(line)
                    }
                default:
                    guard let kind = metadataKind,
                          let position = Int(value), (1...Self.columnLimit).contains(position),
                          !metadata.values.contains(position - 1) else {
                        throw StudyTextImportError.invalidHeader(line)
                    }
                    metadata[kind] = position - 1
                }
                directives[key] = value.lowercased()
            } else {
                ignoredHeaderCount += 1
            }
            Self.consumeNewline(bytes, cursor: &cursor)
            line += 1
        }

        let (parsedRows, issues) = try Self.parseRows(bytes, start: cursor, firstLine: line)
        var rows = parsedRows
        if rows.isEmpty, let issue = issues.first { throw StudyTextImportError.malformedFile(issue.line) }
        let width = rows.map { $0.cells.count }.max() ?? 0
        guard metadata.values.allSatisfy({ $0 < width }) else { throw StudyTextImportError.missingColumn }
        let columns = (0..<width).filter { !metadata.values.contains($0) }
        guard columns.count >= 2 else { throw StudyTextImportError.missingFields }

        if let noteType = metadata[.notetype], Set(rows.map({ $0[noteType] })).count > 1 {
            throw StudyTextImportError.mixedNoteTypes
        }
        let html = directives["html"] == "true"
        if html {
            for row in rows.indices {
                for column in columns where rows[row].cells.indices.contains(column) {
                    rows[row].cells[column] = StudyTextMarkup.plainText(rows[row].cells[column])
                }
            }
        }
        self.columns = columns
        self.rows = rows
        self.issues = issues
        self.metadata = metadata
        self.ignoredHeaderCount = ignoredHeaderCount
        self.html = html
    }

    func sample(for column: Int) -> String? {
        rows.prefix(3).lazy.map { $0[column] }.first { !$0.isEmpty }
    }

    func preview(_ mapping: Mapping) -> Preview? {
        let selected = [mapping.word, mapping.definition] + (mapping.sentence.map { [$0] } ?? [])
        guard Set(selected).count == selected.count, selected.allSatisfy(columns.contains) else { return nil }
        var notes: [Note] = []
        var issues = issues
        for row in rows {
            let word = row[mapping.word]
            let definition = row[mapping.definition]
            let sentence = row[mapping.sentence]
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !definition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                issues.append(Issue(line: row.line, reason: .missingRequiredText))
                continue
            }
            let guid = row[metadata[.guid]]
            // Length framing guarantees that tabs and newlines within fields cannot change the field boundaries.
            let fields = guid.isEmpty ? [word, definition, sentence] : [guid]
            var digest = SHA256()
            for field in fields {
                digest.update(data: Data("\(field.utf8.count):".utf8))
                digest.update(data: Data(field.utf8))
            }
            let prefix = guid.isEmpty ? "text:" : "guid:"
            let key = prefix + Data(digest.finalize()).base64EncodedString()
            notes.append(Note(key: key, word: word, definition: definition, sentence: sentence))
        }
        return Preview(notes: notes, issues: issues.sorted { $0.line < $1.line })
    }

    private enum CellState { case start, text, quoted, afterQuote, malformed }

    private static func parseRows(_ bytes: [UInt8], start: Int, firstLine: Int) throws -> ([Row], [Issue]) {
        var cursor = start
        var line = firstLine
        var rowLine = line
        var quoteLine = line
        var rows: [Row] = []
        var issues: [Issue] = []
        var cells: [String] = []
        var cell: [UInt8] = []
        var state = CellState.start

        func finishCell() throws {
            guard cells.count < columnLimit else { throw StudyTextImportError.columnLimit }
            cells.append(String(decoding: cell, as: UTF8.self))
            cell.removeAll(keepingCapacity: true)
        }

        func finishRow() throws {
            if state == .start, cells.isEmpty { return }
            guard rows.count + issues.count < rowLimit else { throw StudyTextImportError.rowLimit }
            if state == .malformed {
                issues.append(Issue(line: rowLine, reason: .quotes))
            } else {
                try finishCell()
                rows.append(Row(line: rowLine, cells: cells))
            }
            cells.removeAll(keepingCapacity: true)
            cell.removeAll(keepingCapacity: true)
            state = .start
        }

        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == 10 || byte == 13 {
                let before = cursor
                consumeNewline(bytes, cursor: &cursor)
                line += 1
                if state == .quoted {
                    cell.append(contentsOf: bytes[before..<cursor])
                    guard cell.count <= cellLimit else { throw StudyTextImportError.cellLimit }
                } else {
                    try finishRow()
                    rowLine = line
                }
                continue
            }
            cursor += 1
            if state == .malformed { continue }
            switch (state, byte) {
            case (.start, 34):
                state = .quoted
                quoteLine = line
            case (.quoted, 34):
                if cursor < bytes.count, bytes[cursor] == 34 {
                    cell.append(byte)
                    cursor += 1
                } else {
                    state = .afterQuote
                }
            case (.quoted, _):
                cell.append(byte)
            case (_, 9):
                try finishCell()
                state = .start
            case (.afterQuote, _), (.text, 34):
                state = .malformed
            default:
                cell.append(byte)
                state = .text
            }
            guard cell.count <= cellLimit else { throw StudyTextImportError.cellLimit }
        }
        guard state != .quoted else { throw StudyTextImportError.unterminatedQuote(quoteLine) }
        try finishRow()
        return (rows, issues)
    }

    private static func consumeNewline(_ bytes: [UInt8], cursor: inout Int) {
        guard cursor < bytes.count else { return }
        let leading = bytes[cursor]
        cursor += 1
        if leading == 13, cursor < bytes.count, bytes[cursor] == 10 { cursor += 1 }
    }
}

// Isolate text from markup without a browser, attributed HTML importer, or resource loader.
private enum StudyTextMarkup {
    private static let tags = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?(?:-->|\z)|<![A-Za-z][^>]*>|<(/?)([a-zA-Z][a-zA-Z0-9:-]*)(?=[\s/>])(?:[^"'<>]|"[^"]*"|'[^']*')*>"#
    )
    private static let hiddenTags: Set<String> = ["script", "style", "iframe", "object", "audio", "video", "svg", "template", "title"]
    private static let lineTags: Set<String> = ["br", "hr", "p", "div", "li", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6"]
    private static let sound = try! NSRegularExpression(pattern: #"\[sound:[^\]\r\n]*\]"#)
    private static let entities = try! NSRegularExpression(pattern: #"&(?:#[xX][0-9a-fA-F]{1,8}|#[0-9]{1,8}|[a-zA-Z][a-zA-Z0-9]{1,31});"#)
    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "thinsp": "\u{2009}", "ensp": "\u{2002}", "emsp": "\u{2003}", "hellip": "…", "ndash": "–", "mdash": "—",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»",
        "bull": "•", "middot": "·", "times": "×", "divide": "÷", "copy": "©", "reg": "®", "trade": "™",
    ]

    static func plainText(_ html: String) -> String {
        let source = html as NSString
        var text = ""
        var cursor = 0
        var hiddenTag: String?
        tags.enumerateMatches(in: html, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            guard let match else { return }
            if hiddenTag == nil {
                text += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            cursor = NSMaxRange(match.range)
            guard match.range(at: 2).location != NSNotFound else { return }
            let tag = source.substring(with: match.range(at: 2)).lowercased()
            let closing = match.range(at: 1).length > 0
            if let hidden = hiddenTag {
                if closing, tag == hidden { hiddenTag = nil }
            } else if !closing, hiddenTags.contains(tag), source.character(at: cursor - 2) != 47 {
                hiddenTag = tag
            } else if lineTags.contains(tag), !text.isEmpty, text.last?.isNewline != true {
                text.append("\n")
            }
        }
        if hiddenTag == nil { text += source.substring(from: cursor) }
        text = sound.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: "")
        let plain = NSMutableString(string: text)
        for match in entities.matches(in: text, range: NSRange(location: 0, length: plain.length)).reversed() {
            let entity = plain.substring(with: NSRange(location: match.range.location + 1, length: match.range.length - 2))
            if let value = decode(entity) { plain.replaceCharacters(in: match.range, with: value) }
        }
        return (plain as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode(_ entity: String) -> String? {
        guard entity.hasPrefix("#") else { return named[entity] }
        let number = entity.dropFirst()
        let hex = number.first == "x" || number.first == "X"
        guard let code = UInt32(hex ? number.dropFirst() : number, radix: hex ? 16 : 10),
              let scalar = Unicode.Scalar(code), code >= 32 || [9, 10, 13].contains(code),
              !(127...159).contains(code) else { return nil }
        return String(scalar)
    }
}
