import BrowLingoCore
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

struct LearningDeck: Identifiable, Hashable, Sendable {
    let id: Int64
    let name: String
    let cardCount: Int
    let dueCount: Int
    let nextReview: Date?
    let language: LanguageTag?
    let directlyLinked: Bool
}

struct LearningOverview: Sendable {
    let decks: [LearningDeck]
    let selectedDeckID: Int64?

    var selectedDeck: LearningDeck? { decks.first { $0.id == selectedDeckID } }
}

struct ReviewCard: Equatable, Sendable {
    let deckID: Int64
    let word: SavedWord
    let intervalSeconds: Int
    let revision: Int64
    let studyContext: StudyContext?
}

enum ReviewRating: String, CaseIterable, Identifiable, Sendable {
    case again, hard, good, easy

    var id: Self { self }
    var title: String { rawValue.capitalized }

    func interval(after previous: Int) -> Int {
        let day = 86_400
        let limit = 365 * day
        let previous = min(previous, limit)
        switch self {
        case .again: return 600
        case .hard: return min(limit, max(6 * 3_600, previous + previous / 5))
        case .good: return min(limit, max(day, previous * 2))
        case .easy: return min(limit, max(4 * day, previous * 3))
        }
    }
}

enum LearningError: LocalizedError {
    case invalidDeckName, duplicateDeckName, unavailableDeck, reviewChanged, deckLanguageRequired

    var errorDescription: String? {
        switch self {
        case .invalidDeckName: "Enter a deck name of 1 to 60 characters."
        case .duplicateDeckName: "A deck with that name already exists."
        case .unavailableDeck: "This deck is unavailable."
        case .reviewChanged: "This card is no longer due. Starting the next available review."
        case .deckLanguageRequired: String(localized: "Assign a front language to this deck before saving words.")
        }
    }
}

private struct DatabaseError: LocalizedError {
    var errorDescription: String? { "Browlingo couldn’t access the local library." }
}

final class Database {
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

    func transaction<T>(writing: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(writing ? "BEGIN IMMEDIATE" : "BEGIN")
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

    static func bind(_ value: Int64, to index: Int32, in statement: OpaquePointer) throws {
        try check(sqlite3_bind_int64(statement, index, value))
    }

    static func bind(_ value: Date, to index: Int32, in statement: OpaquePointer) throws {
        try check(sqlite3_bind_double(statement, index, value.timeIntervalSince1970))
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
    static let defaultLearningProfile = "default"

    private let directory: URL
    private let learningProfile: String
    private var database: Database?
    private var dictionaryIndexSchemaReady = false

    init(directory: URL, learningProfile: String = LocalLibrary.defaultLearningProfile) {
        self.directory = directory
        self.learningProfile = learningProfile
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
            let version = try db.evaluate("PRAGMA user_version") { statement in
                try Database.check(sqlite3_step(statement), SQLITE_ROW)
                return sqlite3_column_int(statement, 0)
            }
            if version == 0 { try Self.migrateLearning(in: db) }
            if version < 2 { try Self.migrateProfiles(in: db) }
            if version < 3 { try Self.migratePageTools(in: db) }
            if version < 4 {
                try db.execute("""
                    ALTER TABLE definitions ADD COLUMN inflection_classes INTEGER NOT NULL DEFAULT 0;
                    PRAGMA user_version = 4;
                    """)
            }
            if version < 5 {
                try db.execute("""
                    ALTER TABLE dictionaries ADD COLUMN source_language TEXT NOT NULL DEFAULT '';
                    ALTER TABLE study_profiles ADD COLUMN inflection_language TEXT NOT NULL DEFAULT '';
                    ALTER TABLE profile_dictionaries ADD COLUMN inflection_language TEXT NOT NULL DEFAULT '';
                    ALTER TABLE definitions ADD COLUMN inflection_tags TEXT NOT NULL DEFAULT '';
                    PRAGMA user_version = 5;
                    """)
            }
            if version < 6 {
                try Self.migrateDictionaryLanguages(in: db)
            }
            if version < 7 { try Self.migrateSharedDecks(in: db) }
            if version < 8 { try Self.migrateLanguageSearch(in: db) }
            if version < 9 {
                try db.execute("""
                    ALTER TABLE study_profiles ADD COLUMN translation_settings TEXT NOT NULL DEFAULT '{}';
                    PRAGMA user_version = 9;
                    """)
                try Self.normalizeLegacyDictionarySources(in: db)
            }
            if version < 10 {
                try db.execute("""
                    CREATE TABLE IF NOT EXISTS dictionary_spelling_aliases(
                        dictionary_id INTEGER NOT NULL REFERENCES dictionaries(id) ON DELETE CASCADE,
                        term TEXT NOT NULL, reading TEXT NOT NULL, alias TEXT NOT NULL,
                        PRIMARY KEY(dictionary_id, term, reading, alias)
                    ) WITHOUT ROWID;
                    CREATE TRIGGER IF NOT EXISTS reset_dictionary_spelling_aliases AFTER UPDATE OF count ON dictionaries
                    BEGIN
                        DELETE FROM dictionary_spelling_aliases WHERE dictionary_id = new.id;
                    END;
                    PRAGMA user_version = 10;
                    """)
            }
            if version < 11 {
                try db.execute("""
                    ALTER TABLE learning_cards ADD COLUMN study_excerpt TEXT;
                    ALTER TABLE learning_cards ADD COLUMN study_source_label TEXT;
                    PRAGMA user_version = 11;
                    """)
            }
            if version < 12 {
                try db.execute("""
                    ALTER TABLE learning_cards ADD COLUMN import_key TEXT;
                    CREATE UNIQUE INDEX learning_import_key ON learning_cards(deck_id, import_key)
                        WHERE import_key IS NOT NULL;
                    PRAGMA user_version = 12;
                    """)
            }
            if version < 13 {
                try db.execute("""
                    ALTER TABLE definitions ADD COLUMN structured_pos TEXT NOT NULL DEFAULT '';
                    PRAGMA user_version = 13;
                    """)
            }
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
        try DictionaryIndex.validateAliases(index.aliases)

        let db = try connection()
        return try db.transaction {
            let id = try db.evaluate("""
                INSERT INTO dictionaries(title, revision, count, source_language, target_language) VALUES (?, ?, 0, ?, ?)
                ON CONFLICT(title) DO UPDATE SET revision = excluded.revision, source_language = excluded.source_language,
                    target_language = excluded.target_language RETURNING id
                """) { statement in
                try Database.bind(title, to: 1, in: statement)
                try Database.bind(index.revision, to: 2, in: statement)
                try Database.bind(index.sourceLanguage?.rawValue ?? "", to: 3, in: statement)
                try Database.bind(index.targetLanguage?.rawValue ?? "", to: 4, in: statement)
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
                INSERT INTO definitions(dictionary_id, term, reading, term_key, reading_key, text, score,
                                        inflection_tags, structured_pos)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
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
                            try Database.bind(row.inflectionTags, to: 8, in: statement)
                            try Database.bind(row.structuredPOS, to: 9, in: statement)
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
            try Self.importSpellingAliases(index.aliases, dictionary: id, in: db)
            try addDictionaryToProfiles(id, in: db)
            try Self.recordDictionaryLanguages(id, in: db)
            return DictionaryInfo(id: id, title: title, revision: index.revision, count: count)
        }
    }

    private static func importSpellingAliases(_ spellings: [DictionaryIndex.Spelling], dictionary: Int64,
                                              in db: Database) throws {
        guard !spellings.isEmpty else { return }
        try db.evaluate("""
            INSERT INTO dictionary_spelling_aliases(dictionary_id, term, reading, alias)
            SELECT ?1, ?2, ?3, ?4
            WHERE EXISTS (
                SELECT 1 FROM definitions
                WHERE dictionary_id = ?1 AND term_key = ?5 AND term = ?2 AND reading = ?3
            ) RETURNING alias
            """) { statement in
            try Database.bind(dictionary, to: 1, in: statement)
            for spelling in spellings {
                try Database.bind(spelling.term, to: 2, in: statement)
                try Database.bind(spelling.reading, to: 3, in: statement)
                try Database.bind(key(spelling.term), to: 5, in: statement)
                for alias in spelling.aliases {
                    try Database.bind(alias, to: 4, in: statement)
                    let result = sqlite3_step(statement)
                    guard result != SQLITE_DONE else { throw DictionaryImportError.invalidData }
                    try Database.check(result, SQLITE_ROW)
                    try Database.check(sqlite3_step(statement), SQLITE_DONE)
                    try Database.check(sqlite3_reset(statement))
                }
            }
        }
    }

    func prepareDictionaryIndexBatch(using independent: IndependentDictionary = .exact) throws -> Bool {
        let db = try connection()
        if !dictionaryIndexSchemaReady {
            try independent.createSchema(in: db)
            dictionaryIndexSchemaReady = true
        }
        return try independent.prepareBatch(in: db)
    }

    func lookupPage(_ request: LookupRequest, rules: InstalledLanguageRules? = nil,
                    progress: DictionaryLookupProgress?, pageSize: Int) throws -> DictionaryLookupPage {
        try Task.checkCancellation()
        let db = try connection()
        return try db.transaction(writing: false) {
            // A legacy match can still succeed if loading dictionary assignments fails.
            let sources = progress == nil ? Result { try profileDictionaries(in: db) } : nil
            var state: DictionaryLookupProgress
            var inflectionIndexReady: Bool?
            if let progress {
                state = progress
            } else {
                var match: IndependentDictionaryMatch?
                if let input = request.dictionaryInput, let sources = try? sources?.get() {
                    if let rules {
                        let index = IndependentDictionary(pack: rules)
                        let ready = (try? index.isReady(in: db)) ?? false
                        inflectionIndexReady = ready
                        match = try? index.lookup(input, profile: learningProfile, dictionaries: sources,
                                                  in: db, indexReady: ready)
                    }
                    if match == nil {
                        match = try? IndependentDictionary.exact.lookup(input, profile: learningProfile,
                                                                         dictionaries: sources, in: db)
                    }
                }
                state = DictionaryLookupProgress(match: match)
            }
            let limit = min(max(pageSize, 1), 31)
            var definitions: [Definition] = []
            while definitions.count <= limit {
                try Task.checkCancellation()
                if let next = state.takeNext() {
                    definitions.append(next)
                } else if state.legacyHasMore {
                    let fetchLimit = limit + 1 - definitions.count
                    let batch = try lookup(request.candidates, limit: fetchLimit, offset: state.legacyOffset)
                    state.appendLegacy(batch, fetchLimit: fetchLimit)
                } else {
                    break
                }
            }
            if definitions.count > limit {
                state.lookahead = definitions.removeLast()
            }
            var setup: DictionaryLookupSetup?
            if definitions.isEmpty, let sources = try sources?.get() {
                if sources.isEmpty {
                    setup = .importDictionary
                } else if !sources.contains(where: \.enabled) {
                    setup = .dictionaryAssignments
                }
            }
            return DictionaryLookupPage(definitions: definitions, selection: state.selection,
                                        hasMore: state.lookahead != nil, progress: state, setup: setup,
                                        inflectionIndexReady: inflectionIndexReady)
        }
    }

    func lookup(_ candidates: [String], japanese: JapaneseTapContext? = nil,
                pack: InflectionPack? = nil, limit: Int = 8, offset: Int = 0) throws -> [Definition] {
        let db = try connection()
        let limit = Int64(min(max(limit, 1), 32))
        let offset = Int64(max(offset, 0))
        var tried = Set<String>()
        let keys = candidates.prefix(20).filter { $0.utf8.count <= 512 }.map(Self.key)
        let normalized = keys.filter { !$0.isEmpty && tried.insert($0).inserted }
        let probes = Self.lookupProbes(normalized, japanese: japanese, pack: pack)
        if probes.count > normalized.count || offset > 0 {
            return try lookupInflections(probes, language: pack?.language, limit: limit, offset: offset, in: db)
        }
        return try db.evaluate("""
            SELECT d.id, d.term, d.reading, d.text, b.title
            FROM definitions d JOIN dictionaries b ON d.dictionary_id = b.id
            JOIN profile_dictionaries p ON p.dictionary_id = b.id AND p.profile_key = ?2 AND p.enabled = 1
            WHERE d.term_key = ?1 OR d.reading_key = ?1
            ORDER BY (d.term_key = ?1) DESC, p.position, d.score DESC, d.id LIMIT ?3
            """) { statement in
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.bind(limit, to: 3, in: statement)
            for key in normalized {
                try Database.bind(key, to: 1, in: statement)
                let found = try Database.rows(statement) { Self.definition(from: statement) }
                if !found.isEmpty { return found }
                try Database.check(sqlite3_reset(statement))
            }
            return []
        }
    }

    private struct LookupProbe: Encodable {
        let word: String
        let span: Int
        let exact: Bool
        let tags: [String]
        let bit: Int64
        let alternate: Bool
        var headwordOnly = false
        var allowUntaggedHeadword = false
    }

    private static func spellingKeys(_ word: String) -> [String] {
        let straight = word.replacingOccurrences(of: "’", with: "'")
        let curly = straight.replacingOccurrences(of: "'", with: "’")
        return [word] + [straight, curly].filter { $0 != word && straight != curly }
    }

    private static func lookupProbes(_ words: [String], japanese: JapaneseTapContext?, pack: InflectionPack?) -> [LookupProbe] {
        var surfaces = words
        if let pack, pack.language == .japanese, let japanese {
            var seen = Set(words)
            let recovered = japanese.nearbySpans().map(key).filter {
                seen.insert($0).inserted && !pack.analyses(of: $0).isEmpty
            }
            surfaces += recovered.sorted { $0.count > $1.count }.prefix(48)
            surfaces.sort { $0.count > $1.count }
        }
        var probes: [LookupProbe] = []
        for (rank, surface) in surfaces.enumerated() {
            for (variant, word) in spellingKeys(surface).enumerated() {
                probes.append(LookupProbe(word: word, span: rank, exact: true, tags: [], bit: 0, alternate: variant > 0))
            }
            guard let pack else { continue }
            if pack.language == .english {
                probes += englishProbes(surface, rank: rank, pack: pack)
            } else {
                for lemma in pack.analyses(of: surface) {
                    guard let entry = pack.classes[lemma.wordClass] else { continue }
                    probes.append(LookupProbe(word: lemma.word, span: rank, exact: false, tags: entry.tags,
                                              bit: entry.legacyBit ?? 0, alternate: lemma.alternate))
                }
            }
        }
        return probes
    }

    private static let contractionBases: Set<String> = [
        "he", "she", "it", "that", "what", "who", "where", "when", "how", "there", "here", "let", "which"
    ]

    private static func englishProbes(_ surface: String, rank: Int, pack: InflectionPack) -> [LookupProbe] {
        let parts = surface.split(separator: " ", maxSplits: 1)
        guard let first = parts.first else { return [] }
        let tail = parts.count == 2 ? " " + String(parts[1]) : ""
        var probes = pack.analyses(of: String(first)).compactMap { lemma -> LookupProbe? in
            guard (tail.isEmpty || lemma.wordClass == "verb"), let entry = pack.classes[lemma.wordClass] else { return nil }
            return LookupProbe(word: lemma.word + tail, span: rank, exact: false, tags: entry.tags, bit: 0,
                               alternate: lemma.alternate, headwordOnly: true,
                               allowUntaggedHeadword: lemma.wholeWord || !tail.isEmpty)
        }
        if tail.isEmpty, surface.hasSuffix("'s") || surface.hasSuffix("’s"), let nouns = pack.classes["noun"] {
            let base = String(surface.dropLast(2))
            if base.count > 1, !contractionBases.contains(base) {
                for (variant, word) in spellingKeys(base).enumerated() {
                    probes.append(LookupProbe(word: word, span: rank, exact: false, tags: nouns.tags, bit: 0,
                                              alternate: variant > 0, headwordOnly: true, allowUntaggedHeadword: true))
                }
            }
        }
        return probes
    }

    private func lookupInflections(_ probes: [LookupProbe], language: InflectionLanguage?,
                                   limit: Int64, offset: Int64, in db: Database) throws -> [Definition] {
        let payload = String(decoding: try JSONEncoder().encode(probes), as: UTF8.self)
        return try db.evaluate("""
            WITH probes(word, span, exact, tags, bit, alternate, headword_only, allow_untagged) AS (
                SELECT json_extract(value, '$.word'), json_extract(value, '$.span'),
                       json_extract(value, '$.exact'), json_extract(value, '$.tags'),
                       json_extract(value, '$.bit'), json_extract(value, '$.alternate'),
                       json_extract(value, '$.headwordOnly'), json_extract(value, '$.allowUntaggedHeadword')
                FROM json_each(?1)
            ),
            matches AS MATERIALIZED (
                SELECT d.id, d.term, d.reading, d.text, b.title, probes.span,
                       probes.exact, d.term_key = probes.word AS headword,
                       p.position, d.score, probes.alternate
                FROM probes
                JOIN definitions d ON d.term_key = probes.word OR d.reading_key = probes.word
                JOIN dictionaries b ON b.id = d.dictionary_id
                JOIN profile_dictionaries p ON p.dictionary_id = b.id AND p.profile_key = ?2 AND p.enabled = 1
                WHERE probes.exact OR (
                    (
                        COALESCE(NULLIF(NULLIF(b.source_language, ''), 'und'), p.inflection_language) = ?3
                        OR COALESCE(NULLIF(NULLIF(b.source_language, ''), 'und'), p.inflection_language) LIKE (?3 || '-%')
                    )
                    AND EXISTS (SELECT 1 FROM study_profiles WHERE id = ?2 AND inflection_language = ?3)
                    AND (NOT probes.headword_only OR d.term_key = probes.word)
                    AND ((probes.allow_untagged AND d.term_key = probes.word AND d.inflection_tags = '')
                         OR (d.inflection_classes & probes.bit) != 0 OR EXISTS (
                        SELECT 1 FROM json_each(probes.tags) tag WHERE instr(d.inflection_tags, ' ' || tag.value || ' ') > 0
                    ))
                )
            ),
            best AS (SELECT span, exact FROM matches ORDER BY span, exact DESC LIMIT 1)
            SELECT m.id, m.term, m.reading, m.text, m.title
            FROM matches m JOIN best ON m.span = best.span AND m.exact = best.exact
            GROUP BY m.id
            ORDER BY MAX(m.headword) DESC, MIN(CASE WHEN m.exact THEN m.alternate ELSE 0 END),
                     m.position, MIN(m.alternate), m.score DESC, m.id LIMIT ?4 OFFSET ?5
            """) { statement in
            try Database.bind(payload, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.bind(language?.rawValue ?? "", to: 3, in: statement)
            try Database.bind(limit, to: 4, in: statement)
            try Database.bind(offset, to: 5, in: statement)
            return try Database.rows(statement) { Self.definition(from: statement) }
        }
    }

    private static func definition(from statement: OpaquePointer) -> Definition {
        Definition(id: sqlite3_column_int64(statement, 0), term: Database.text(statement, 1),
                   reading: Database.text(statement, 2), text: Database.text(statement, 3),
                   dictionary: Database.text(statement, 4))
    }

    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

extension LocalLibrary {
    private static func migrateProfiles(in db: Database) throws {
        try db.execute("""
            CREATE TABLE study_profiles(
                id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL UNIQUE,
                engine TEXT NOT NULL DEFAULT 'google', language TEXT NOT NULL DEFAULT 'automatic'
            );
            CREATE TABLE active_study_profile(
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                profile_key TEXT NOT NULL REFERENCES study_profiles(id)
            );
            CREATE TABLE profile_dictionaries(
                profile_key TEXT NOT NULL REFERENCES study_profiles(id),
                dictionary_id INTEGER NOT NULL REFERENCES dictionaries(id) ON DELETE CASCADE,
                enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
                position INTEGER NOT NULL, PRIMARY KEY(profile_key, dictionary_id)
            );
            """)
        try db.evaluate("INSERT INTO study_profiles(id, name, name_key) VALUES (?, 'Default', 'default')") { statement in
            try Database.bind(defaultLearningProfile, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
        try selectProfile(defaultLearningProfile, in: db)
        try db.evaluate("""
            INSERT INTO profile_dictionaries(profile_key, dictionary_id, enabled, position)
            SELECT ?, id, 1, id FROM dictionaries
            """) { statement in
            try Database.bind(defaultLearningProfile, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
        try db.execute("PRAGMA user_version = 2")
    }

    func profiles() throws -> ProfileOverview {
        let rows = try connection().evaluate("""
            SELECT p.id, p.name, p.engine, p.language, p.id = a.profile_key, p.inflection_language
            FROM study_profiles p CROSS JOIN active_study_profile a ORDER BY p.rowid
            """) { statement in
            try Database.rows(statement) {
                let search = SearchSettings(engine: SearchEngine(rawValue: Database.text(statement, 2)) ?? .google,
                                            language: SearchLanguage(rawValue: Database.text(statement, 3)) ?? .automatic)
                let profile = StudyProfile(id: Database.text(statement, 0), name: Database.text(statement, 1), search: search,
                                           inflectionLanguage: InflectionLanguage(rawValue: Database.text(statement, 5)))
                return (profile: profile, active: sqlite3_column_int(statement, 4) == 1)
            }
        }
        guard let active = rows.first(where: { $0.active }) else { throw ProfileError.unavailable }
        return ProfileOverview(profiles: rows.map(\.profile), active: active.profile)
    }

    func createProfile(_ name: String) throws {
        let name = try Self.profileName(name)
        let id = UUID().uuidString
        let db = try connection()
        try db.transaction {
            try db.evaluate("""
                INSERT INTO study_profiles(id, name, name_key) VALUES (?, ?, ?)
                ON CONFLICT(name_key) DO NOTHING RETURNING id
                """) { statement in
                try Database.bind(id, to: 1, in: statement)
                try Database.bind(name, to: 2, in: statement)
                try Database.bind(Self.key(name), to: 3, in: statement)
                let result = sqlite3_step(statement)
                guard result != SQLITE_DONE else { throw ProfileError.duplicateName }
                try Database.check(result, SQLITE_ROW)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            try addExistingDictionaries(to: id, in: db)
            try Self.selectProfile(id, in: db)
        }
    }

    func renameProfile(_ id: String, to name: String) throws {
        let name = try Self.profileName(name)
        try connection().evaluate("UPDATE study_profiles SET name = ?1, name_key = ?2 WHERE id = ?3 RETURNING id") { statement in
            try Database.bind(name, to: 1, in: statement)
            try Database.bind(Self.key(name), to: 2, in: statement)
            try Database.bind(id, to: 3, in: statement)
            let result = sqlite3_step(statement)
            if result == SQLITE_CONSTRAINT { throw ProfileError.duplicateName }
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    private static func profileName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, name.utf8.count <= 512,
              !name.containsControlCode else { throw ProfileError.invalidName }
        return name
    }

    private func addExistingDictionaries(to id: String, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO profile_dictionaries(profile_key, dictionary_id, enabled, position)
            SELECT ?, id, 0, id FROM dictionaries
            """) { statement in
            try Database.bind(id, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func selectProfile(_ id: String) throws {
        try Self.selectProfile(id, in: connection())
    }

    private static func selectProfile(_ id: String, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO active_study_profile(singleton, profile_key)
            SELECT 1, id FROM study_profiles WHERE id = ?
            ON CONFLICT(singleton) DO UPDATE SET profile_key = excluded.profile_key RETURNING profile_key
            """) { statement in
            try Database.bind(id, to: 1, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func setSearch(_ settings: SearchSettings) throws {
        try connection().evaluate("""
            UPDATE study_profiles SET engine = ?, language = ? WHERE id = ? RETURNING id
            """) { statement in
            try Database.bind(settings.engine.rawValue, to: 1, in: statement)
            try Database.bind(settings.language.rawValue, to: 2, in: statement)
            try Database.bind(learningProfile, to: 3, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    private static func migrateLanguageSearch(in db: Database) throws {
        try db.execute("""
            CREATE TABLE language_search_options(
                id INTEGER PRIMARY KEY, tag TEXT NOT NULL, engine TEXT NOT NULL,
                UNIQUE(tag, engine), UNIQUE(id, tag)
            );
            CREATE TABLE profile_language_search(
                profile_key TEXT NOT NULL REFERENCES study_profiles(id) ON DELETE CASCADE,
                tag TEXT NOT NULL, option_id INTEGER NOT NULL, results_language TEXT NOT NULL DEFAULT 'automatic',
                PRIMARY KEY(profile_key, tag),
                FOREIGN KEY(option_id, tag) REFERENCES language_search_options(id, tag) ON DELETE CASCADE
            );
            PRAGMA user_version = 8;
            """)
    }

    func languageSearchCandidates() throws -> [LanguageSearchCandidate] {
        try connection().evaluate("""
            SELECT o.id, o.tag, o.engine, p.results_language
            FROM language_search_options o
            LEFT JOIN profile_language_search p ON p.option_id = o.id AND p.profile_key = ?
            ORDER BY o.tag, o.engine
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            return try Database.rows(statement) {
                let active = sqlite3_column_type(statement, 3) != SQLITE_NULL
                return (sqlite3_column_int64(statement, 0), Database.text(statement, 1), Database.text(statement, 2),
                        active ? Database.text(statement, 3) : nil)
            }.compactMap { id, rawTag, rawEngine, results in
                guard let tag = LanguageTag(rawTag), let engine = SearchEngine(rawValue: rawEngine) else { return nil }
                let settings = results.map { SearchSettings(engine: engine, language: SearchLanguage(rawValue: $0) ?? .automatic) }
                return LanguageSearchCandidate(id: id, tag: tag, engine: engine, activeSettings: settings)
            }
        }
    }

    func addLanguageSearchCandidate(tag: LanguageTag, engine: SearchEngine) throws {
        try connection().evaluate("""
            INSERT INTO language_search_options(tag, engine) VALUES (?, ?)
            ON CONFLICT(tag, engine) DO NOTHING
            """) { statement in
            try Database.bind(tag.rawValue, to: 1, in: statement)
            try Database.bind(engine.rawValue, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func setLanguageSearchCandidate(_ id: Int64, enabled: Bool) throws {
        let sql = enabled ? """
            INSERT INTO profile_language_search(profile_key, tag, option_id)
            SELECT ?1, tag, id FROM language_search_options WHERE id = ?2
            ON CONFLICT(profile_key, tag) DO UPDATE
                SET option_id = excluded.option_id, results_language = 'automatic'
                WHERE profile_language_search.option_id != excluded.option_id
            """ : """
            DELETE FROM profile_language_search WHERE profile_key = ?1 AND option_id = ?2
            """
        try connection().evaluate(sql) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            try Database.bind(id, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func setCandidateResultsLanguage(_ id: Int64, language: SearchLanguage) throws {
        try connection().evaluate("""
            UPDATE profile_language_search SET results_language = ?3
            WHERE profile_key = ?1 AND option_id = ?2
              AND EXISTS (SELECT 1 FROM language_search_options WHERE id = ?2 AND engine = 'google')
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            try Database.bind(id, to: 2, in: statement)
            try Database.bind(language.rawValue, to: 3, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func webTranslationPreferences() throws -> WebTranslationPreferences {
        try connection().evaluate("SELECT translation_settings FROM study_profiles WHERE id = ?") { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            let data = Data(Database.text(statement, 0).utf8)
            return (try? JSONDecoder().decode(WebTranslationPreferences.self, from: data)) ?? WebTranslationPreferences()
        }
    }

    func setWebTranslationPreferences(_ settings: WebTranslationPreferences) throws {
        let data = try JSONEncoder().encode(settings)
        try connection().evaluate("UPDATE study_profiles SET translation_settings = ? WHERE id = ? RETURNING id") { statement in
            try Database.bind(String(decoding: data, as: UTF8.self), to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func setInflectionLanguage(_ language: InflectionLanguage?) throws {
        try connection().evaluate("UPDATE study_profiles SET inflection_language = ? WHERE id = ? RETURNING id") { statement in
            try Database.bind(language?.rawValue ?? "", to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.unavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func assignDictionaryLanguage(_ id: Int64, language: InflectionLanguage?) throws {
        try setDictionaryLanguage(id, language: language.flatMap { LanguageTag($0.rawValue) }, definitions: false)
    }

    func setDictionaryLanguage(_ id: Int64, language: LanguageTag?, definitions: Bool) throws {
        let assignment = definitions ? "target_language" : "inflection_language"
        let metadata = definitions ? "target_language" : "source_language"
        let db = try connection()
        try db.transaction {
            try updateDictionaryLanguage(id, language: language, assignment: assignment, metadata: metadata, in: db)
            try Self.recordDictionaryLanguages(id, in: db)
        }
    }

    private func updateDictionaryLanguage(_ id: Int64, language: LanguageTag?, assignment: String, metadata: String,
                                          in db: Database) throws {
        try db.evaluate("""
            UPDATE profile_dictionaries SET \(assignment) = ?1
            WHERE profile_key = ?2 AND dictionary_id = ?3
                  AND EXISTS (SELECT 1 FROM dictionaries WHERE id = ?3 AND \(metadata) IN ('', 'und'))
            RETURNING dictionary_id
            """) { statement in
            try Database.bind(language?.rawValue ?? "", to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.bind(id, to: 3, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.dictionaryUnavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    private static func normalizeLegacyDictionarySources(in db: Database) throws {
        let oldTags = try db.evaluate("SELECT DISTINCT source_language FROM dictionaries WHERE source_language != ''") { statement in
            try Database.rows(statement) { Database.text(statement, 0) }
        }
        for old in oldTags {
            let canonical = LanguageTag(old)?.rawValue ?? ""
            guard canonical != old else { continue }
            try db.evaluate("UPDATE dictionaries SET source_language = ? WHERE source_language = ?") { statement in
                try Database.bind(canonical, to: 1, in: statement)
                try Database.bind(old, to: 2, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
        }
    }

    private static func migrateDictionaryLanguages(in db: Database) throws {
        try db.execute("""
            ALTER TABLE dictionaries ADD COLUMN target_language TEXT NOT NULL DEFAULT '';
            ALTER TABLE profile_dictionaries ADD COLUMN target_language TEXT NOT NULL DEFAULT '';
            CREATE TABLE dictionary_language_history(
                dictionary_id INTEGER NOT NULL, dictionary_title TEXT NOT NULL, profile_key TEXT NOT NULL,
                source_language TEXT NOT NULL, target_language TEXT NOT NULL,
                PRIMARY KEY(dictionary_id, dictionary_title, profile_key, source_language, target_language)
            );
            PRAGMA user_version = 6;
            """)
        try recordDictionaryLanguages(nil, in: db)
    }

    // Snapshots remain independent of the current archive and survive its replacement or deletion.
    private static func recordDictionaryLanguages(_ id: Int64?, in db: Database) throws {
        try db.evaluate("""
            INSERT OR IGNORE INTO dictionary_language_history
                (dictionary_id, dictionary_title, profile_key, source_language, target_language)
            SELECT id, title, '', CASE WHEN source_language = 'und' THEN '' ELSE source_language END, target_language
            FROM dictionaries
            WHERE (?1 IS NULL OR id = ?1) AND (source_language NOT IN ('', 'und') OR target_language != '')
            UNION ALL
            SELECT d.id, d.title, p.profile_key,
                   COALESCE(NULLIF(NULLIF(d.source_language, ''), 'und'), p.inflection_language),
                   COALESCE(NULLIF(d.target_language, ''), p.target_language)
            FROM dictionaries d JOIN profile_dictionaries p ON p.dictionary_id = d.id
            WHERE (?1 IS NULL OR d.id = ?1)
              AND ((d.source_language IN ('', 'und') AND p.inflection_language != '')
                   OR (d.target_language = '' AND p.target_language != ''))
            """) { statement in
            if let id { try Database.bind(id, to: 1, in: statement) }
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func dictionaryLanguageHistory() throws -> [LanguageTag] {
        let codes = try connection().evaluate("""
            SELECT source_language FROM dictionary_language_history WHERE source_language != ''
            UNION SELECT target_language FROM dictionary_language_history WHERE target_language != ''
            ORDER BY 1
            """) { statement in
            try Database.rows(statement) { Database.text(statement, 0) }
        }
        return Set(codes.compactMap { LanguageTag($0) }).sorted { $0.rawValue < $1.rawValue }
    }

    func profileDictionaries() throws -> [ProfileDictionary] {
        try profileDictionaries(in: connection())
    }

    private func profileDictionaries(in db: Database) throws -> [ProfileDictionary] {
        try db.evaluate("""
            SELECT d.id, d.title, d.revision, d.count, p.enabled, d.source_language, p.inflection_language,
                   d.target_language, p.target_language
            FROM profile_dictionaries p JOIN dictionaries d ON d.id = p.dictionary_id
            WHERE p.profile_key = ? ORDER BY p.position, d.id
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            return try Database.rows(statement) {
                let dictionary = DictionaryInfo(id: sqlite3_column_int64(statement, 0), title: Database.text(statement, 1),
                                                revision: Database.text(statement, 2), count: Int(sqlite3_column_int64(statement, 3)))
                return ProfileDictionary(dictionary: dictionary, enabled: sqlite3_column_int(statement, 4) == 1,
                                         sourceLanguage: LanguageTag(Database.text(statement, 5)),
                                         assignedLanguage: LanguageTag(Database.text(statement, 6)),
                                         definitionLanguage: LanguageTag(Database.text(statement, 7)),
                                         assignedDefinitionLanguage: LanguageTag(Database.text(statement, 8)))
            }
        }
    }

    func setDictionary(_ id: Int64, enabled: Bool) throws {
        try connection().evaluate("""
            UPDATE profile_dictionaries SET enabled = ? WHERE profile_key = ? AND dictionary_id = ? RETURNING dictionary_id
            """) { statement in
            try Database.bind(enabled ? Int64(1) : 0, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.bind(id, to: 3, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw ProfileError.dictionaryUnavailable }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func moveDictionary(_ id: Int64, up: Bool) throws {
        let db = try connection()
        try db.transaction {
            var order = try profileDictionaries(in: db).map(\.id)
            guard let index = order.firstIndex(of: id) else { throw ProfileError.dictionaryUnavailable }
            let other = index + (up ? -1 : 1)
            guard order.indices.contains(other) else { return }
            order.swapAt(index, other)
            try db.evaluate("UPDATE profile_dictionaries SET position = ?1 WHERE profile_key = ?2 AND dictionary_id = ?3") { statement in
                try Database.bind(learningProfile, to: 2, in: statement)
                for (position, id) in order.enumerated() {
                    try Database.bind(Int64(position), to: 1, in: statement)
                    try Database.bind(id, to: 3, in: statement)
                    try Database.check(sqlite3_step(statement), SQLITE_DONE)
                    try Database.check(sqlite3_reset(statement))
                }
            }
        }
    }

    private func addDictionaryToProfiles(_ id: Int64, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO profile_dictionaries(profile_key, dictionary_id, enabled, position)
            SELECT s.id, ?1, s.id = ?2, COALESCE(MAX(p.position) + 1, 0)
            FROM study_profiles s LEFT JOIN profile_dictionaries p ON p.profile_key = s.id
            GROUP BY s.id
            ON CONFLICT(profile_key, dictionary_id) DO NOTHING
            """) { statement in
            try Database.bind(id, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }
}

extension LocalLibrary {
    private static func migrateLearning(in db: Database) throws {
        try db.execute("""
            CREATE TABLE learning_decks(
                id INTEGER PRIMARY KEY, profile_key TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL,
                UNIQUE(profile_key, name_key)
            );
            CREATE TABLE learning_selection(
                profile_key TEXT PRIMARY KEY, deck_id INTEGER NOT NULL REFERENCES learning_decks(id)
            );
            CREATE TABLE learning_cards(
                deck_id INTEGER NOT NULL REFERENCES learning_decks(id) ON DELETE CASCADE,
                word_id INTEGER NOT NULL REFERENCES saved(id) ON DELETE CASCADE,
                due_at REAL NOT NULL, interval_seconds INTEGER NOT NULL DEFAULT 0,
                revision INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(deck_id, word_id)
            );
            CREATE INDEX learning_due ON learning_cards(deck_id, due_at, word_id);
            """)
        try ensureLearningProfile(defaultLearningProfile, in: db)
        try db.evaluate("""
            INSERT INTO learning_cards(deck_id, word_id, due_at)
            SELECT s.deck_id, w.id, 0 FROM saved w, learning_selection s WHERE s.profile_key = ?
            """) { statement in
            try Database.bind(defaultLearningProfile, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
        try db.execute("PRAGMA user_version = 1")
    }

    private static func ensureLearningProfile(_ profile: String, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO learning_decks(profile_key, name, name_key)
            VALUES (?, 'General', 'general') ON CONFLICT(profile_key, name_key) DO NOTHING
            """) { statement in
            try Database.bind(profile, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
        try db.evaluate("""
            INSERT INTO learning_selection(profile_key, deck_id)
            SELECT profile_key, id FROM learning_decks WHERE profile_key = ? AND name_key = 'general'
            ON CONFLICT(profile_key) DO NOTHING
            """) { statement in
            try Database.bind(profile, to: 1, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    private static func migrateSharedDecks(in db: Database) throws {
        try db.execute("""
            ALTER TABLE learning_decks ADD COLUMN language_tag TEXT NOT NULL DEFAULT '';
            CREATE TABLE learning_profile_decks(
                profile_key TEXT NOT NULL REFERENCES study_profiles(id) ON DELETE CASCADE,
                deck_id INTEGER NOT NULL REFERENCES learning_decks(id) ON DELETE CASCADE,
                PRIMARY KEY(profile_key, deck_id)
            );
            INSERT INTO learning_profile_decks(profile_key, deck_id)
                SELECT d.profile_key, d.id FROM learning_decks d JOIN study_profiles p ON p.id = d.profile_key;
            CREATE INDEX learning_deck_profiles ON learning_profile_decks(deck_id);
            PRAGMA user_version = 7;
            """)
    }

    func learningOverview(now: Date = .now) throws -> LearningOverview {
        let rows = try connection().evaluate("""
            SELECT d.id, d.name, COUNT(c.word_id), COUNT(CASE WHEN c.due_at <= ?1 THEN 1 END),
                   MIN(CASE WHEN c.due_at > ?1 THEN c.due_at END), d.id = s.deck_id, d.language_tag,
                   p.deck_id IS NOT NULL
            FROM learning_decks d
            LEFT JOIN learning_selection s ON s.profile_key = ?2
            LEFT JOIN learning_profile_decks p ON p.profile_key = ?2 AND p.deck_id = d.id
            LEFT JOIN learning_cards c ON c.deck_id = d.id
            GROUP BY d.id ORDER BY d.id
            """) { statement in
            try Database.bind(now, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            return try Database.rows(statement) {
                let nextReview = sqlite3_column_type(statement, 4) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
                let deck = LearningDeck(id: sqlite3_column_int64(statement, 0), name: Database.text(statement, 1),
                                        cardCount: Int(sqlite3_column_int64(statement, 2)),
                                        dueCount: Int(sqlite3_column_int64(statement, 3)), nextReview: nextReview,
                                        language: LanguageTag(Database.text(statement, 6)),
                                        directlyLinked: sqlite3_column_int(statement, 7) == 1)
                return (deck: deck, selected: sqlite3_column_int(statement, 5) == 1)
            }
        }
        let selected = rows.first(where: { $0.selected }) ?? rows.first(where: { $0.deck.directlyLinked })
        return LearningOverview(decks: rows.map(\.deck), selectedDeckID: selected?.deck.id)
    }

    func createLearningDeck(_ name: String, language: LanguageTag) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, name.utf8.count <= 512,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw LearningError.invalidDeckName
        }
        let db = try connection()
        try db.transaction {
            let id = try db.evaluate("""
                INSERT INTO learning_decks(profile_key, name, name_key, language_tag) VALUES ('', ?, ?, ?)
                ON CONFLICT(profile_key, name_key) DO NOTHING RETURNING id
                """) { statement in
                try Database.bind(name, to: 1, in: statement)
                try Database.bind(Self.deckNameKey(name, language: language), to: 2, in: statement)
                try Database.bind(language.rawValue, to: 3, in: statement)
                let result = sqlite3_step(statement)
                guard result != SQLITE_DONE else { throw LearningError.duplicateDeckName }
                try Database.check(result, SQLITE_ROW)
                let id = sqlite3_column_int64(statement, 0)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
                return id
            }
            try linkDeck(id, in: db)
            try selectLearningDeck(id, in: db)
        }
    }

    // New decks have no owner. The old ownership column is retained to avoid rewriting live card and selection FKs.
    private static func deckNameKey(_ name: String, language: LanguageTag) -> String {
        key(name) + "\u{1f}" + language.rawValue
    }

    func assignDeckLanguage(_ id: Int64, language: LanguageTag) throws {
        try connection().evaluate("""
            UPDATE learning_decks SET language_tag = ?1 WHERE id = ?2 AND language_tag = ''
            RETURNING id
            """) { statement in
            try Database.bind(language.rawValue, to: 1, in: statement)
            try Database.bind(id, to: 2, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw LearningError.unavailableDeck }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func setDeckLinked(_ id: Int64, linked: Bool) throws {
        let db = try connection()
        if linked {
            try linkDeck(id, in: db)
        } else {
            try db.evaluate("DELETE FROM learning_profile_decks WHERE profile_key = ? AND deck_id = ?") { statement in
                try Database.bind(learningProfile, to: 1, in: statement)
                try Database.bind(id, to: 2, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
        }
    }

    private func linkDeck(_ id: Int64, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO learning_profile_decks(profile_key, deck_id) VALUES (?, ?)
            ON CONFLICT(profile_key, deck_id) DO NOTHING
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            try Database.bind(id, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func deleteLearningDeck(_ id: Int64) throws {
        let db = try connection()
        try db.transaction {
            // Text imports own their saved words. Regular dictionary saves can be shared across decks.
            try db.evaluate("""
                DELETE FROM saved WHERE id IN (
                    SELECT word_id FROM learning_cards WHERE deck_id = ? AND import_key IS NOT NULL
                )
                """) { statement in
                try Database.bind(id, to: 1, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            try db.evaluate("DELETE FROM learning_selection WHERE deck_id = ?") { statement in
                try Database.bind(id, to: 1, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            try db.evaluate("DELETE FROM learning_decks WHERE id = ?") { statement in
                try Database.bind(id, to: 1, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
        }
    }

    func selectLearningDeck(_ id: Int64) throws {
        try selectLearningDeck(id, in: connection())
    }

    private func selectLearningDeck(_ id: Int64, in db: Database) throws {
        try db.evaluate("""
            INSERT INTO learning_selection(profile_key, deck_id)
            SELECT ?2, id FROM learning_decks WHERE id = ?1
            ON CONFLICT(profile_key) DO UPDATE SET deck_id = excluded.deck_id
            RETURNING deck_id
            """) { statement in
            try Database.bind(id, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw LearningError.unavailableDeck }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func save(_ definition: Definition, to deckID: Int64? = nil, studyContext: StudyContext? = nil,
              now: Date = .now) throws {
        let db = try connection()
        try db.transaction {
            let deck = try writableDeck(deckID, in: db)
            try db.evaluate("""
                INSERT INTO saved(term, reading, text, dictionary) VALUES (?, ?, ?, ?)
                ON CONFLICT(term, reading, text, dictionary) DO NOTHING
                """) { statement in
                try Self.bindDefinition(definition, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            try db.evaluate("""
                INSERT INTO learning_cards(deck_id, word_id, due_at, study_excerpt, study_source_label)
                SELECT ?5, id, ?6, ?7, ?8 FROM saved WHERE term = ?1 AND reading = ?2 AND text = ?3 AND dictionary = ?4
                ON CONFLICT(deck_id, word_id) DO NOTHING
                """) { statement in
                try Self.bindDefinition(definition, in: statement)
                try Database.bind(deck, to: 5, in: statement)
                try Database.bind(now, to: 6, in: statement)
                if let studyContext {
                    try Database.bind(studyContext.excerpt, to: 7, in: statement)
                    if let label = studyContext.sourceLabel { try Database.bind(label, to: 8, in: statement) }
                }
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
        }
    }

    private func writableDeck(_ deckID: Int64?, in db: Database) throws -> Int64 {
        try db.evaluate("""
            SELECT id, language_tag FROM learning_decks
            WHERE id = COALESCE(?2, (
                SELECT deck_id FROM learning_selection WHERE profile_key = ?1
            ), (
                SELECT MIN(deck_id) FROM learning_profile_decks WHERE profile_key = ?1
            ))
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            if let deckID { try Database.bind(deckID, to: 2, in: statement) }
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw LearningError.unavailableDeck }
            try Database.check(result, SQLITE_ROW)
            guard !Database.text(statement, 1).isEmpty else { throw LearningError.deckLanguageRequired }
            return sqlite3_column_int64(statement, 0)
        }
    }

    func importStudyText(_ preview: StudyTextImport.Preview, to deckID: Int64, now: Date = .now) throws -> Int {
        guard !preview.notes.isEmpty else { throw StudyTextImportError.noNotes }
        let db = try connection()
        return try db.transaction {
            let deck = try writableDeck(deckID, in: db)
            let inserted = try db.evaluate("""
                SELECT 1 FROM learning_cards WHERE deck_id = ? AND import_key = ?
                """) { existing in
                try db.evaluate("""
                    INSERT INTO saved(term, reading, text, dictionary) VALUES (?, '', ?, ?) RETURNING id
                    """) { word in
                    try db.evaluate("""
                        INSERT INTO learning_cards(deck_id, word_id, due_at, study_excerpt, import_key)
                        VALUES (?, ?, ?, ?, ?)
                        """) { card in
                        var count = 0
                        for note in preview.notes {
                            try Database.bind(deck, to: 1, in: existing)
                            try Database.bind(note.key, to: 2, in: existing)
                            let result = sqlite3_step(existing)
                            try Database.check(sqlite3_reset(existing))
                            if result == SQLITE_ROW { continue }
                            try Database.check(result, SQLITE_DONE)

                            // Reserve a dictionary identity per imported card so equal visible notes can coexist
                            // with each other and with dictionary saves. Dictionary titles cannot contain NUL.
                            try Database.bind(note.word, to: 1, in: word)
                            try Database.bind(note.definition, to: 2, in: word)
                            try Database.bind("\0text:\(deck):\(note.key)", to: 3, in: word)
                            try Database.check(sqlite3_step(word), SQLITE_ROW)
                            let wordID = sqlite3_column_int64(word, 0)
                            try Database.check(sqlite3_step(word), SQLITE_DONE)
                            try Database.check(sqlite3_reset(word))

                            try Database.bind(deck, to: 1, in: card)
                            try Database.bind(wordID, to: 2, in: card)
                            try Database.bind(now, to: 3, in: card)
                            try Database.bind(note.sentence, to: 4, in: card)
                            try Database.bind(note.key, to: 5, in: card)
                            try Database.check(sqlite3_step(card), SQLITE_DONE)
                            try Database.check(sqlite3_reset(card))
                            count += 1
                        }
                        return count
                    }
                }
            }
            try selectLearningDeck(deck, in: db)
            return inserted
        }
    }

    func savedDecks(for definitions: [Definition]) throws -> [Int64: Set<Int64>] {
        guard !definitions.isEmpty else { return [:] }
        return try connection().evaluate("""
            SELECT c.deck_id FROM saved w JOIN learning_cards c ON c.word_id = w.id
            WHERE term = ?1 AND reading = ?2 AND text = ?3 AND dictionary = ?4
            """) { statement in
            var matches: [Int64: Set<Int64>] = [:]
            for definition in definitions {
                try Self.bindDefinition(definition, in: statement)
                matches[definition.id] = Set(try Database.rows(statement) { sqlite3_column_int64(statement, 0) })
                try Database.check(sqlite3_reset(statement))
            }
            return matches
        }
    }

    func nextReview(in deckID: Int64, now: Date = .now) throws -> ReviewCard? {
        try connection().evaluate("""
            SELECT w.id, w.term, w.reading, w.text, w.dictionary, c.interval_seconds, c.revision,
                   c.study_excerpt, c.study_source_label, c.import_key IS NOT NULL
            FROM learning_cards c JOIN saved w ON w.id = c.word_id
            WHERE c.deck_id = ?1 AND c.due_at <= ?2
            ORDER BY c.due_at, c.word_id LIMIT 1
            """) { statement in
            try Database.bind(deckID, to: 1, in: statement)
            try Database.bind(now, to: 2, in: statement)
            return try Database.rows(statement) {
                let imported = sqlite3_column_int(statement, 9) == 1
                let word = SavedWord(id: sqlite3_column_int64(statement, 0), term: Database.text(statement, 1),
                                     reading: Database.text(statement, 2), text: Database.text(statement, 3),
                                     dictionary: imported ? String(localized: "Imported text") : Database.text(statement, 4))
                let excerpt = Database.text(statement, 7)
                let context = imported ? StudyContext(importedSentence: excerpt) :
                    StudyContext(storedExcerpt: excerpt, sourceLabel: Database.text(statement, 8))
                return ReviewCard(deckID: deckID, word: word, intervalSeconds: Int(sqlite3_column_int64(statement, 5)),
                                  revision: sqlite3_column_int64(statement, 6), studyContext: context)
            }.first
        }
    }

    func grade(_ card: ReviewCard, as rating: ReviewRating, now: Date = .now) throws -> Date {
        let interval = rating.interval(after: card.intervalSeconds)
        let due = now.addingTimeInterval(TimeInterval(interval))
        try connection().evaluate("""
            UPDATE learning_cards
            SET due_at = ?1, interval_seconds = ?2, revision = revision + 1, successful_last_review = ?7
            WHERE deck_id = ?3 AND word_id = ?4 AND revision = ?5 AND due_at <= ?6
            RETURNING word_id
            """) { statement in
            try Database.bind(due, to: 1, in: statement)
            try Database.bind(Int64(interval), to: 2, in: statement)
            try Database.bind(card.deckID, to: 3, in: statement)
            try Database.bind(card.word.id, to: 4, in: statement)
            try Database.bind(card.revision, to: 5, in: statement)
            try Database.bind(now, to: 6, in: statement)
            try Database.bind(Int64(rating == .good || rating == .easy ? 1 : 0), to: 7, in: statement)
            let result = sqlite3_step(statement)
            guard result != SQLITE_DONE else { throw LearningError.reviewChanged }
            try Database.check(result, SQLITE_ROW)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
        return due
    }

    private static func bindDefinition(_ definition: Definition, in statement: OpaquePointer) throws {
        for (offset, value) in [definition.term, definition.reading, definition.text, definition.dictionary].enumerated() {
            try Database.bind(value, to: Int32(offset + 1), in: statement)
        }
    }
}

extension LocalLibrary {
    private static func migratePageTools(in db: Database) throws {
        try db.execute("""
            ALTER TABLE learning_cards ADD COLUMN successful_last_review INTEGER NOT NULL DEFAULT 0
                CHECK (successful_last_review IN (0, 1));
            CREATE TABLE reading_list(
                id INTEGER PRIMARY KEY,
                profile_key TEXT NOT NULL REFERENCES study_profiles(id) ON DELETE CASCADE,
                url TEXT NOT NULL,
                title TEXT NOT NULL,
                saved_at REAL NOT NULL,
                coverage_known INTEGER,
                coverage_total INTEGER,
                coverage_partial INTEGER NOT NULL DEFAULT 0 CHECK (coverage_partial IN (0, 1)),
                UNIQUE(profile_key, url),
                CHECK ((coverage_known IS NULL AND coverage_total IS NULL AND coverage_partial = 0)
                  OR (coverage_known IS NOT NULL AND coverage_total IS NOT NULL
                      AND coverage_total BETWEEN 1 AND 15000 AND coverage_known BETWEEN 0 AND coverage_total))
            );
            CREATE INDEX reading_list_recent ON reading_list(profile_key, saved_at DESC, id DESC);
            PRAGMA user_version = 3;
            """)
    }

    func indexedWords(in deckID: Int64) throws -> [IndexedStudyWord] {
        try connection().evaluate("""
            SELECT w.id, w.term, w.reading, w.dictionary, c.import_key IS NOT NULL
            FROM learning_cards c
            JOIN saved w ON w.id = c.word_id
            WHERE c.deck_id = ?1 ORDER BY w.id
            """) { statement in
            try Database.bind(deckID, to: 1, in: statement)
            return try Database.rows(statement) {
                IndexedStudyWord(id: sqlite3_column_int64(statement, 0), term: Database.text(statement, 1),
                                 reading: Database.text(statement, 2),
                                 dictionary: sqlite3_column_int(statement, 4) == 1
                                     ? String(localized: "Imported text") : Database.text(statement, 3))
            }
        }
    }

    func pageVocabulary() throws -> PageVocabulary {
        try connection().evaluate("""
            SELECT w.term, MAX(CASE
                WHEN c.successful_last_review = 1 AND c.interval_seconds >= 604800 THEN 2
                WHEN c.revision > 0 THEN 1 ELSE 0 END) AS rank
            FROM learning_cards c
            JOIN learning_profile_decks p ON p.deck_id = c.deck_id
            JOIN saved w ON w.id = c.word_id
            WHERE p.profile_key = ?
            GROUP BY w.term ORDER BY rank DESC, w.term COLLATE BINARY LIMIT 8001
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            var entries: [PageVocabulary.Entry] = []
            var length = 0
            var count = 0
            var partial = false
            for (term, rank) in try Database.rows(statement, map: {
                (Database.text(statement, 0), sqlite3_column_int(statement, 1))
            }) {
                count += 1
                let size = term.utf16.count
                if count > 8_000 || size > 256 || length + size > 240_000 {
                    partial = true
                    continue
                }
                entries.append(.init(term: term, status: .init(rank: rank)))
                length += size
            }
            return PageVocabulary(entries: entries, partial: partial)
        }
    }

    func readingList() throws -> [ReadingListEntry] {
        try connection().evaluate("""
            SELECT id, url, title, saved_at, coverage_known, coverage_total, coverage_partial
            FROM reading_list WHERE profile_key = ? ORDER BY saved_at DESC, id DESC
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            return try Database.rows(statement) { () -> ReadingListEntry? in
                guard let url = try? BrowserAddress.explicitPageURL(Database.text(statement, 1)) else { return nil }
                let coverage = sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : PageCoverage(
                    known: Int(sqlite3_column_int64(statement, 4)), total: Int(sqlite3_column_int64(statement, 5)),
                    partial: sqlite3_column_int(statement, 6) != 0
                )
                return ReadingListEntry(id: sqlite3_column_int64(statement, 0), url: url,
                                        title: Database.text(statement, 2),
                                        savedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                                        coverage: coverage)
            }.compactMap { $0 }
        }
    }

    func savePage(url rawURL: String, title rawTitle: String, coverage: PageCoverage?, now: Date = .now) throws {
        let url = try BrowserAddress.explicitPageURL(rawURL)
        let sanitizedTitle = String(decoding: rawTitle.utf16.prefix(512), as: UTF16.self)
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = sanitizedTitle.isEmpty ? (url.host ?? url.absoluteString) : sanitizedTitle
        try connection().evaluate("""
            INSERT INTO reading_list(profile_key, url, title, saved_at, coverage_known, coverage_total, coverage_partial)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(profile_key, url) DO NOTHING
            """) { statement in
            try Database.bind(learningProfile, to: 1, in: statement)
            try Database.bind(url.absoluteString, to: 2, in: statement)
            try Database.bind(title, to: 3, in: statement)
            try Database.bind(now, to: 4, in: statement)
            if let coverage {
                try Database.bind(Int64(coverage.known), to: 5, in: statement)
                try Database.bind(Int64(coverage.total), to: 6, in: statement)
            }
            try Database.bind(Int64(coverage?.partial == true ? 1 : 0), to: 7, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func removePage(_ id: Int64) throws {
        try connection().evaluate("DELETE FROM reading_list WHERE id = ? AND profile_key = ?") { statement in
            try Database.bind(id, to: 1, in: statement)
            try Database.bind(learningProfile, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_DONE)
        }
    }
}

private struct DictionaryIndex: Decodable {
    let title: String
    let revision: String
    let format: Int?
    let version: Int?
    let sourceLanguage: LanguageTag?
    let targetLanguage: LanguageTag?
    let aliases: [Spelling]

    struct Spelling: Decodable {
        let term: String
        let reading: String
        let aliases: [String]
    }

    private struct SpellingTarget: Hashable {
        let term: String
        let reading: String
    }

    private enum CodingKeys: CodingKey {
        case title, revision, format, version, sourceLanguage, targetLanguage, browlingoAliases
    }

    static func validateAliases(_ spellings: [Spelling]) throws {
        guard spellings.count <= 4_096 else { throw DictionaryImportError.limitsExceeded }
        var targets: Set<SpellingTarget> = []
        for spelling in spellings {
            let target = SpellingTarget(term: spelling.term, reading: spelling.reading)
            guard !spelling.term.isEmpty, spelling.term.utf8.count <= 512, spelling.reading.utf8.count <= 512,
                  !spelling.term.contains("\0"), !spelling.reading.contains("\0"),
                  targets.insert(target).inserted, (1...16).contains(spelling.aliases.count),
                  Set(spelling.aliases).count == spelling.aliases.count,
                  spelling.aliases.allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          $0.utf8.count <= 512 && !$0.contains("\0")
                  }) else { throw DictionaryImportError.invalidData }
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        revision = try values.decode(String.self, forKey: .revision)
        format = try values.decodeIfPresent(Int.self, forKey: .format)
        version = try values.decodeIfPresent(Int.self, forKey: .version)
        sourceLanguage = (try? values.decode(String.self, forKey: .sourceLanguage)).flatMap { LanguageTag($0) }
        targetLanguage = (try? values.decode(String.self, forKey: .targetLanguage)).flatMap { LanguageTag($0) }
        aliases = try values.decodeIfPresent([Spelling].self, forKey: .browlingoAliases) ?? []
    }
}

private struct DictionaryRow {
    let term: String
    let reading: String
    let text: String
    let score: Double
    let inflectionTags: String
    let structuredPOS: String

    init?(_ value: Any) throws {
        guard let row = value as? [Any], row.count == 8,
              let term = row[0] as? String, let reading = row[1] as? String,
              row[2] is String || row[2] is NSNull, let rules = row[3] as? String,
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
        let metadata = rules.isEmpty ? (row[2] as? String ?? "") : rules
        let tags = metadata.utf8.count <= 1_024
            ? metadata.split(whereSeparator: \.isWhitespace).prefix(32).map(String.init).filter(PackJSON.identifier) : []
        self.inflectionTags = tags.isEmpty ? "" : " " + tags.joined(separator: " ") + " "
        // Legacy tags can include display labels. Only use the term bank's rules field as POS evidence.
        let structured = rules.utf8.count <= 1_024 && !rules.contains("\0")
            ? rules.split(whereSeparator: \.isWhitespace) : []
        self.structuredPOS = structured.count <= 32 ? structured.joined(separator: " ") : ""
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
