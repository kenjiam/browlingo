import CoreFoundation
import Foundation
import SQLite3

struct Definition: Identifiable, Equatable, Sendable {
    let id: Int64
    let term: String
    let reading: String
    let text: String
    let dictionary: String
}

struct DictionaryInfo: Identifiable, Equatable, Sendable {
    let id: Int64
    let title: String
    let revision: String
    let count: Int
}

struct SavedWord: Identifiable, Equatable, Sendable {
    let id: Int64
    let term: String
    let reading: String
    let text: String
    let dictionary: String
}

private struct DatabaseError: LocalizedError {
    var errorDescription: String? { "Browlingo couldn’t access the local library." }
}

private final class Database {
    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw DatabaseError()
        }
        handle = db
        sqlite3_busy_timeout(db, 3_000)
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError() }
    }

    func evaluate<T>(_ sql: String, with body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DatabaseError()
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    static func bind(_ value: String, to index: Int32, in statement: OpaquePointer) throws {
        let bytes = value.utf8CString
        let result = bytes.withUnsafeBufferPointer {
            sqlite3_bind_text(statement, index, $0.baseAddress, Int32($0.count - 1), transient)
        }
        guard result == SQLITE_OK else { throw DatabaseError() }
    }

    static func check(_ result: Int32, _ expected: Int32 = SQLITE_OK) throws {
        guard result == expected else { throw DatabaseError() }
    }

    static func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, index) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index))), as: UTF8.self)
    }

    static func rows<T>(_ statement: OpaquePointer, map: () -> T) throws -> [T] {
        var values: [T] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            values.append(map())
            result = sqlite3_step(statement)
        }
        try check(result, SQLITE_DONE)
        return values
    }
}

actor LocalLibrary {
    private let directory: URL
    private var database: Database?

    init(directory: URL) {
        self.directory = directory
    }

    private func connection() throws -> Database {
        if let database { return database }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try Database(url: directory.appending(path: "library.sqlite"))
        try db.execute("PRAGMA foreign_keys = ON")
        try db.transaction {
            try db.execute("""
                CREATE TABLE IF NOT EXISTS dictionaries(
                    id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE, revision TEXT NOT NULL, count INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS definitions(
                    id INTEGER PRIMARY KEY, dictionary_id INTEGER NOT NULL REFERENCES dictionaries(id) ON DELETE CASCADE,
                    term TEXT NOT NULL, reading TEXT NOT NULL, term_key TEXT NOT NULL, reading_key TEXT NOT NULL,
                    text TEXT NOT NULL, score REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS definition_term ON definitions(term_key, dictionary_id, score DESC);
                CREATE INDEX IF NOT EXISTS definition_reading ON definitions(reading_key, dictionary_id, score DESC);
                CREATE TABLE IF NOT EXISTS saved(
                    id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, text TEXT NOT NULL,
                    dictionary TEXT NOT NULL,
                    UNIQUE(term, reading, text, dictionary)
                );
                """)
        }
        database = db
        return db
    }

    func dictionaries() throws -> [DictionaryInfo] {
        try connection().evaluate("SELECT id, title, revision, count FROM dictionaries ORDER BY id") { statement in
            try Database.rows(statement) {
                DictionaryInfo(id: sqlite3_column_int64(statement, 0), title: Database.text(statement, 1),
                               revision: Database.text(statement, 2), count: Int(sqlite3_column_int64(statement, 3)))
            }
        }
    }

    func importArchive(at url: URL) throws -> DictionaryInfo {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var archive: Result<DictionaryArchive, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { localURL in
            archive = Result { try DictionaryArchive(url: localURL) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let archive else { throw DictionaryImportError.invalidArchive }
        return try importArchive(archive.get())
    }

    func importArchive(_ archive: DictionaryArchive) throws -> DictionaryInfo {
        let index: DictionaryIndex
        do { index = try JSONDecoder().decode(DictionaryIndex.self, from: archive.read("index.json")) }
        catch is DecodingError { throw DictionaryImportError.invalidData }

        let title = index.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 512, index.revision.utf8.count <= 512,
              !title.contains("\0"), !index.revision.contains("\0") else {
            throw DictionaryImportError.invalidData
        }
        guard (index.format ?? index.version) == 3 else { throw DictionaryImportError.unsupportedVersion }

        let db = try connection()
        return try db.transaction {
            let id = try db.evaluate("""
                INSERT INTO dictionaries(title, revision, count) VALUES (?, ?, 0)
                ON CONFLICT(title) DO UPDATE SET revision = excluded.revision RETURNING id
                """) { statement in
                try Database.bind(title, to: 1, in: statement)
                try Database.bind(index.revision, to: 2, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_ROW)
                let id = sqlite3_column_int64(statement, 0)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
                return id
            }
            try db.evaluate("DELETE FROM definitions WHERE dictionary_id = ?") { statement in
                try Database.check(sqlite3_bind_int64(statement, 1, id))
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            var count = 0
            var examined = 0
            try db.evaluate("""
                INSERT INTO definitions(dictionary_id, term, reading, term_key, reading_key, text, score)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """) { statement in
                for bank in archive.banks {
                    try autoreleasepool {
                        let bytes = try archive.read(bank)
                        guard let rows = (try? JSONSerialization.jsonObject(with: bytes)) as? [Any] else {
                            throw DictionaryImportError.invalidData
                        }
                        for raw in rows {
                            examined += 1
                            guard examined <= 1_500_000 else { throw DictionaryImportError.limitsExceeded }
                            guard let row = try DictionaryRow(raw) else { continue }
                            try Database.check(sqlite3_bind_int64(statement, 1, id))
                            try Database.bind(row.term, to: 2, in: statement)
                            try Database.bind(row.reading, to: 3, in: statement)
                            try Database.bind(Self.key(row.term), to: 4, in: statement)
                            try Database.bind(Self.key(row.reading), to: 5, in: statement)
                            try Database.bind(row.text, to: 6, in: statement)
                            try Database.check(sqlite3_bind_double(statement, 7, row.score))
                            try Database.check(sqlite3_step(statement), SQLITE_DONE)
                            try Database.check(sqlite3_reset(statement))
                            count += 1
                        }
                    }
                }
            }
            guard count > 0 else { throw DictionaryImportError.emptyDictionary }
            try db.evaluate("UPDATE dictionaries SET count = ? WHERE id = ?") { statement in
                try Database.check(sqlite3_bind_int64(statement, 1, Int64(count)))
                try Database.check(sqlite3_bind_int64(statement, 2, id))
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            return DictionaryInfo(id: id, title: title, revision: index.revision, count: count)
        }
    }

    func lookup(_ candidates: [String]) throws -> [Definition] {
        let db = try connection()
        return try db.evaluate("""
            SELECT d.id, d.term, d.reading, d.text, b.title
            FROM definitions d JOIN dictionaries b ON d.dictionary_id = b.id
            WHERE d.term_key = ?1 OR d.reading_key = ?1
            ORDER BY (d.term_key = ?1) DESC, d.dictionary_id, d.score DESC, d.id LIMIT 8
            """) { statement in
            var tried = Set<String>()
            for candidate in candidates.prefix(20) where candidate.utf8.count <= 512 {
                let key = Self.key(candidate)
                guard !key.isEmpty, tried.insert(key).inserted else { continue }
                try Database.bind(key, to: 1, in: statement)
                let found = try Database.rows(statement) {
                    Definition(id: sqlite3_column_int64(statement, 0), term: Database.text(statement, 1),
                               reading: Database.text(statement, 2), text: Database.text(statement, 3),
                               dictionary: Database.text(statement, 4))
                }
                if !found.isEmpty { return found }
                try Database.check(sqlite3_reset(statement))
            }
            return []
        }
    }

    func save(_ definition: Definition) throws {
        try connection().evaluate("""
            INSERT INTO saved(term, reading, text, dictionary) VALUES (?, ?, ?, ?)
            ON CONFLICT(term, reading, text, dictionary) DO NOTHING
            """) { statement in
            for (offset, value) in [definition.term, definition.reading, definition.text, definition.dictionary].enumerated() {
                try Database.bind(value, to: Int32(offset + 1), in: statement)
            }
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func words() throws -> [SavedWord] {
        try connection().evaluate("SELECT id, term, reading, text, dictionary FROM saved ORDER BY id DESC") { statement in
            try Database.rows(statement) {
                SavedWord(id: sqlite3_column_int64(statement, 0), term: Database.text(statement, 1),
                          reading: Database.text(statement, 2), text: Database.text(statement, 3),
                          dictionary: Database.text(statement, 4))
            }
        }
    }

    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

private struct DictionaryIndex: Decodable {
    let title: String
    let revision: String
    let format: Int?
    let version: Int?
}

private struct DictionaryRow {
    let term: String
    let reading: String
    let text: String
    let score: Double

    init?(_ value: Any) throws {
        guard let row = value as? [Any], row.count == 8,
              let term = row[0] as? String, let reading = row[1] as? String,
              row[2] is String || row[2] is NSNull, row[3] is String,
              let score = row[4] as? NSNumber, CFGetTypeID(score) != CFBooleanGetTypeID(), score.doubleValue.isFinite,
              let glossaries = row[5] as? [Any], row[6] is NSNumber, row[7] is String,
              !term.isEmpty, term.utf8.count <= 512, reading.utf8.count <= 512,
              !term.contains("\0"), !reading.contains("\0") else { throw DictionaryImportError.invalidData }

        var pieces: [String] = []
        var budget = 12_000
        for glossary in glossaries where budget > 0 {
            var flattened = ""
            if let literal = glossary as? String {
                Self.append(literal, to: &flattened, budget: &budget)
            } else if let detail = glossary as? [String: Any] {
                switch detail["type"] as? String {
                case "text":
                    if let value = detail["text"] as? String { Self.append(value, to: &flattened, budget: &budget) }
                case "structured-content":
                    Self.flatten(detail["content"], into: &flattened, budget: &budget, depth: 0)
                default: break
                }
            }
            let text = flattened.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { pieces.append(text) }
        }
        guard !pieces.isEmpty else { return nil }
        self.term = term
        self.reading = reading
        self.text = pieces.joined(separator: "\n")
        self.score = score.doubleValue
    }

    private static func append(_ text: String, to result: inout String, budget: inout Int) {
        guard budget > 0 else { return }
        let bytes = text.utf8.prefix(budget)
        result.append(String(decoding: bytes, as: UTF8.self))
        budget -= bytes.count
    }

    private static func flatten(_ value: Any?, into result: inout String, budget: inout Int, depth: Int) {
        guard budget > 0, depth <= 32 else { return }
        if let text = value as? String {
            append(text, to: &result, budget: &budget)
        } else if let children = value as? [Any] {
            for child in children where budget > 0 {
                flatten(child, into: &result, budget: &budget, depth: depth + 1)
            }
        } else if let node = value as? [String: Any], let tag = node["tag"] as? String {
            switch tag {
            case "br":
                append("\n", to: &result, budget: &budget)
            case "div", "li", "ol", "ul", "tr", "details", "summary":
                if !result.isEmpty, !result.hasSuffix("\n") { append("\n", to: &result, budget: &budget) }
                flatten(node["content"], into: &result, budget: &budget, depth: depth + 1)
                if !result.hasSuffix("\n") { append("\n", to: &result, budget: &budget) }
            case "span", "a", "ruby", "table", "thead", "tbody", "tfoot":
                flatten(node["content"], into: &result, budget: &budget, depth: depth + 1)
            case "td", "th":
                flatten(node["content"], into: &result, budget: &budget, depth: depth + 1)
                append(" ", to: &result, budget: &budget)
            default: break
            }
        }
    }
}
