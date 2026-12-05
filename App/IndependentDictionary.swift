import BrowLingoCore
import Foundation
import SQLite3

struct DictionaryInput: Sendable, Equatable {
    let source: SourceText
    let entryPoint: LookupEntryPoint
    let sourceOffset: Int

    static func field(_ text: String) -> Self {
        Self(source: .field(text), entryPoint: .field, sourceOffset: 0)
    }

    static func tap(in text: String, at offset: Int, kind: DocumentKind, documentID: String,
                    revision: UInt64 = 0, unitID: String, sourceOffset: Int = 0) -> Self? {
        let original = text as NSString
        guard offset >= 0, offset < original.length, sourceOffset >= 0,
              sourceOffset <= Int.max - original.length else { return nil }
        let hit = original.rangeOfComposedCharacterSequence(at: offset).location
        let start = original.rangeOfComposedCharacterSequence(at: max(0, hit - 160)).location
        let end = NSMaxRange(original.rangeOfComposedCharacterSequence(at: min(original.length - 1, hit + 160)))
        let window = original.substring(with: NSRange(location: start, length: end - start))
        guard window.utf8.prefix(32_769).count <= 32_768 else { return nil }
        return Self(source: SourceText(documentID: documentID, revision: revision, unitID: unitID,
                                       kind: kind, original: window),
                    entryPoint: .tap(originalUTF16: hit - start), sourceOffset: sourceOffset + start)
    }

    func selection(_ range: LocatedText) -> DictionarySelection {
        DictionarySelection(input: self, text: range.visible, segments: range.segments.map {
            NSRange(location: sourceOffset + $0.start, length: $0.end - $0.start)
        })
    }
}

struct DictionarySelection: Sendable, Equatable {
    let input: DictionaryInput
    let text: String
    let segments: [NSRange]
}

struct IndependentDictionaryMatch: Sendable {
    let definitions: [Definition]
    let selection: DictionarySelection
}

struct DictionaryLookupPage: Sendable {
    let definitions: [Definition]
    let selection: DictionarySelection?
    let hasMore: Bool
    let progress: DictionaryLookupProgress
    let setup: DictionaryLookupSetup?
    let inflectionIndexReady: Bool?
}

enum DictionaryLookupSetup: Equatable, Sendable {
    case importDictionary
    case dictionaryAssignments
}

struct DictionaryLookupProgress: Sendable {
    let selection: DictionarySelection?
    private var independent: ArraySlice<Definition>
    private var legacy: ArraySlice<Definition> = []
    private var seen: Set<Int64>
    var lookahead: Definition?
    private(set) var legacyHasMore = true
    private(set) var legacyOffset = 0

    init(match: IndependentDictionaryMatch?) {
        selection = match?.selection
        let definitions = match?.definitions ?? []
        independent = definitions[...]
        seen = Set(definitions.map(\.id))
    }

    mutating func takeNext() -> Definition? {
        if let lookahead {
            self.lookahead = nil
            return lookahead
        }
        return independent.popFirst() ?? legacy.popFirst()
    }

    mutating func appendLegacy(_ batch: [Definition], fetchLimit: Int) {
        legacyOffset += batch.count
        legacyHasMore = batch.count == fetchLimit
        legacy = batch.filter { seen.insert($0.id).inserted }[...]
    }
}

struct IndependentDictionary: Sendable {
    static let supportedLanguages = ["en", "ja", "ko", "zh"]
    static let exact = Self(pack: nil)
    private static let exactRevision = "3:exact"

    private let rules: LanguageRules
    private let packLanguage: String?
    private let revision: String

    init(pack: InstalledLanguageRules?) {
        rules = pack?.rules ?? .exact
        packLanguage = pack?.release.language.rawValue
        if let release = pack?.release {
            // Sort revisions numerically within this language and retain a separate exact index.
            let digits = String(format: "%07d", release.revision)
            revision = "3:\(release.language.rawValue):\(digits):\(release.sha256)"
        } else {
            revision = Self.exactRevision
        }
    }

    func createSchema(in db: Database) throws {
        try db.transaction {
            try db.execute("""
                CREATE TABLE IF NOT EXISTS independent_lookup_state(
                    revision TEXT PRIMARY KEY, cursor INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS independent_lookup_keys(
                    revision TEXT NOT NULL, dictionary_id INTEGER NOT NULL,
                    language TEXT NOT NULL, lane TEXT NOT NULL, term TEXT NOT NULL,
                    definition_id INTEGER NOT NULL REFERENCES definitions(id) ON DELETE CASCADE,
                    PRIMARY KEY(revision, dictionary_id, language, lane, term, definition_id)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS independent_lookup_definition ON independent_lookup_keys(definition_id);
                CREATE TRIGGER IF NOT EXISTS independent_lookup_reused_id AFTER INSERT ON definitions
                    WHEN EXISTS (SELECT 1 FROM independent_lookup_state WHERE cursor >= new.id)
                BEGIN
                    UPDATE independent_lookup_state SET cursor = new.id - 1 WHERE cursor >= new.id;
                END;
                """)
        }
    }

    /// Commit one bounded batch so work can pause between actor calls and resume after relaunch.
    func prepareBatch(in db: Database) throws -> Bool {
        try Task.checkCancellation()
        return try db.transaction {
            let cursor = try db.evaluate("SELECT cursor FROM independent_lookup_state WHERE revision = ?1") { statement in
                try Database.bind(revision, to: 1, in: statement)
                return try Database.rows(statement) { sqlite3_column_int64(statement, 0) }.first ?? 0
            }
            let rows = try db.evaluate("""
                SELECT d.id, d.dictionary_id, d.term, d.reading, b.source_language
                FROM definitions d JOIN dictionaries b ON b.id = d.dictionary_id
                WHERE d.id > ?1 ORDER BY d.id LIMIT 257
                """) { statement in
                try Database.bind(cursor, to: 1, in: statement)
                return try Database.rows(statement) {
                    (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1),
                     Database.text(statement, 2), Database.text(statement, 3), Database.text(statement, 4))
                }
            }
            let aliases = try spellingAliases(after: cursor, in: db)
            var lastIndexed = cursor
            try db.evaluate("""
                INSERT OR IGNORE INTO independent_lookup_keys(revision, dictionary_id, language, lane, term, definition_id)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                """) { statement in
                try Database.bind(revision, to: 1, in: statement)
                for (id, dictionary, term, reading, source) in rows.prefix(256) {
                    try Task.checkCancellation()
                    let primary = LanguageTag(source)?.primary
                    let languages = primary.map { Self.supportedLanguages.contains($0) ? [$0] : [] }
                        ?? Self.supportedLanguages
                    try Database.bind(dictionary, to: 2, in: statement)
                    try Database.bind(id, to: 6, in: statement)
                    for language in languages where packLanguage == nil || packLanguage == language {
                        let surface = rules.indexKey(term, language: language, lane: .surface)
                        let pronunciation = rules.indexKey(reading, language: language, lane: .reading)
                        try Database.bind(language, to: 3, in: statement)
                        try Self.insertKey(surface, lane: IndexKey.Lane.surface.rawValue, in: statement)
                        try Self.insertKey(pronunciation, lane: IndexKey.Lane.reading.rawValue, in: statement)
                        for alias in aliases[id] ?? [] {
                            let alternative = rules.indexKey(alias, language: language, lane: .surface)
                            if alternative != surface {
                                try Self.insertKey(alternative, lane: "alias", in: statement)
                            }
                        }
                    }
                    lastIndexed = id
                }
            }
            try db.evaluate("""
                INSERT INTO independent_lookup_state(revision, cursor) VALUES (?1, ?2)
                ON CONFLICT(revision) DO UPDATE SET cursor = excluded.cursor
                """) { statement in
                try Database.bind(revision, to: 1, in: statement)
                try Database.bind(lastIndexed, to: 2, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
            if rows.count > 256 { return true }
            return try removeObsoleteBatch(in: db)
        }
    }

    private static func insertKey(_ key: String, lane: String, in statement: OpaquePointer) throws {
        guard !key.isEmpty, key.utf8.count <= 512 else { return }
        try Database.bind(lane, to: 4, in: statement)
        try Database.bind(key, to: 5, in: statement)
        try Database.check(sqlite3_step(statement), SQLITE_DONE)
        try Database.check(sqlite3_reset(statement))
    }

    private func spellingAliases(after cursor: Int64, in db: Database) throws -> [Int64: [String]] {
        try db.evaluate("""
            WITH batch AS MATERIALIZED (
                SELECT id, dictionary_id, term, reading FROM definitions WHERE id > ?1 ORDER BY id LIMIT 256
            )
            SELECT d.id, a.alias FROM batch d JOIN dictionary_spelling_aliases a
                ON a.dictionary_id = d.dictionary_id AND a.term = d.term AND a.reading = d.reading
            """) { statement in
            try Database.bind(cursor, to: 1, in: statement)
            let rows = try Database.rows(statement) { (sqlite3_column_int64(statement, 0), Database.text(statement, 1)) }
            return Dictionary(grouping: rows, by: { $0.0 }).mapValues { $0.map { $0.1 } }
        }
    }

    private func removeObsoleteBatch(in db: Database) throws -> Bool {
        guard let packLanguage else { return false }
        let old = try db.evaluate("""
            SELECT revision FROM independent_lookup_state WHERE revision >= ?1 AND revision < ?2 LIMIT 1
            """) { statement in
            try Database.bind("3:\(packLanguage):", to: 1, in: statement)
            try Database.bind(revision, to: 2, in: statement)
            return try Database.rows(statement) { Database.text(statement, 0) }.first
        }
        guard let old else { return false }
        let remains = try db.evaluate("""
            DELETE FROM independent_lookup_keys
            WHERE (revision, dictionary_id, language, lane, term, definition_id) IN (
                SELECT revision, dictionary_id, language, lane, term, definition_id
                FROM independent_lookup_keys WHERE revision = ?1 LIMIT 257
            ) RETURNING 1
            """) { statement in
            try Database.bind(old, to: 1, in: statement)
            return try Database.rows(statement) { true }.count == 257
        }
        if !remains {
            try db.evaluate("DELETE FROM independent_lookup_state WHERE revision = ?1") { statement in
                try Database.bind(old, to: 1, in: statement)
                try Database.check(sqlite3_step(statement), SQLITE_DONE)
            }
        }
        return true
    }

    func isReady(in db: Database) throws -> Bool {
        try db.evaluate("""
            SELECT count(*) FROM independent_lookup_state
            WHERE revision IN (?1, ?2) AND cursor >= COALESCE((SELECT max(id) FROM definitions), 0)
            """) { statement in
            try Database.bind(revision, to: 1, in: statement)
            try Database.bind(Self.exactRevision, to: 2, in: statement)
            try Database.check(sqlite3_step(statement), SQLITE_ROW)
            return sqlite3_column_int(statement, 0) == (packLanguage == nil ? 1 : 2)
        }
    }

    func lookup(_ input: DictionaryInput, profile: String, dictionaries: [ProfileDictionary],
                in db: Database, indexReady: Bool? = nil) throws -> IndependentDictionaryMatch? {
        var languages: [String] = []
        for dictionary in dictionaries where dictionary.enabled {
            guard let language = dictionary.termLanguage?.primary,
                  Self.supportedLanguages.contains(language), !languages.contains(language) else { continue }
            languages.append(language)
        }
        guard !languages.isEmpty, packLanguage.map(languages.contains) ?? true,
              try indexReady ?? isReady(in: db) else { return nil }

        // The enclosing synchronous read transaction pins the definitions and profile across every batch.
        let generations = Generations(dictionaries: 0, settings: 0)
        let index = SQLiteDictionaryIndex(database: db, revision: revision, profile: profile,
                                          packLanguage: packLanguage, exactRevision: Self.exactRevision,
                                          japaneseVoiceEvidence: rules.hasJapaneseVoiceRules)
        let engine = LookupEngine(generations: generations, settings: .init(candidateLimit: 100),
                                  rules: rules, index: index)
        let request = BrowLingoCore.LookupRequest(languages: languages, source: input.source,
                                                  entryPoint: input.entryPoint, generations: generations)
        let allowed = Set(packLanguage.map { [$0] } ?? [])
        let results = try engine.lookup(request, morphologyLanguages: allowed)
        if let error = index.failure { throw error }

        var seen: Set<Int64> = []
        let definitions = results.candidates.compactMap { candidate -> Definition? in
            guard let id = Int64(candidate.source.entryID), seen.insert(id).inserted else { return nil }
            return Definition(id: id, term: candidate.headword, reading: candidate.reading ?? "",
                              text: candidate.sense.gloss, dictionary: candidate.source.title)
        }
        guard !definitions.isEmpty, let first = results.candidates.first else { return nil }
        return IndependentDictionaryMatch(definitions: definitions, selection: input.selection(first.range))
    }
}

/// Scoped to a single synchronous lookup. The lock serializes the index's nonthrowing protocol calls.
private final class SQLiteDictionaryIndex: LookupIndex, @unchecked Sendable {
    private let database: Database
    private let revision: String
    private let profile: String
    private let packLanguage: String?
    private let exactRevision: String
    private let japaneseVoiceEvidence: Bool
    private let lock = NSLock()
    private var error: (any Error)?
    var failure: (any Error)? { lock.withLock { error } }

    private struct Probe: Encodable {
        let ordinal: Int
        let language: String
        let lane: String
        let term: String
    }

    init(database: Database, revision: String, profile: String, packLanguage: String?, exactRevision: String,
         japaneseVoiceEvidence: Bool) {
        self.database = database
        self.revision = revision
        self.profile = profile
        self.packLanguage = packLanguage
        self.exactRevision = exactRevision
        self.japaneseVoiceEvidence = japaneseVoiceEvidence
    }

    func lookup(_ keys: [IndexKey], rowLimit: Int) -> IndexBatch {
        lock.withLock {
            guard error == nil else { return IndexBatch(rows: [:]) }
            do {
                try Task.checkCancellation()
                return try fetch(keys, rowLimit: rowLimit)
            } catch {
                self.error = error
                return IndexBatch(rows: [:])
            }
        }
    }

    private func fetch(_ keys: [IndexKey], rowLimit: Int) throws -> IndexBatch {
        let probes = keys.enumerated().compactMap { index, key -> Probe? in
            guard key.dictionaryID == nil, key.lane == .surface || key.lane == .reading else { return nil }
            return Probe(ordinal: index, language: key.language, lane: key.lane.rawValue, term: key.term)
        }
        guard !probes.isEmpty else { return IndexBatch(rows: [:]) }
        let payload = String(decoding: try JSONEncoder().encode(probes), as: UTF8.self)
        let limit = min(max(rowLimit, 0), 128)
        return try database.evaluate("""
            WITH probes AS MATERIALIZED (
                SELECT json_extract(value, '$.ordinal') AS ordinal, json_extract(value, '$.language') AS language,
                       json_extract(value, '$.lane') AS lane, json_extract(value, '$.term') AS term
                FROM json_each(?1)
            ),
            lanes AS MATERIALIZED (
                SELECT ordinal, language, lane, term, 0 AS alias FROM probes
                UNION ALL SELECT ordinal, language, 'alias', term, 1 FROM probes WHERE lane = 'surface'
            ),
            active AS MATERIALIZED (
                SELECT d.id, d.title, p.position,
                       COALESCE(NULLIF(NULLIF(d.source_language, ''), 'und'), p.inflection_language) AS language
                FROM profile_dictionaries p JOIN dictionaries d ON d.id = p.dictionary_id
                WHERE p.profile_key = ?2 AND p.enabled = 1
            ),
            hits AS (
                SELECT p.ordinal, a.id AS dictionary_id, a.title, a.position, p.alias, hit.value AS definition_id,
                       row_number() OVER (PARTITION BY p.ordinal ORDER BY p.alias, a.position, a.id, hit.value) AS rank
                FROM lanes p JOIN active a ON a.language = p.language OR a.language LIKE p.language || '-%'
                JOIN json_each((
                    SELECT json_group_array(definition_id) FROM (
                        SELECT definition_id FROM independent_lookup_keys
                        WHERE revision = CASE WHEN p.language = ?5 THEN ?3 ELSE ?6 END AND dictionary_id = a.id
                            AND language = p.language AND lane = p.lane AND term = p.term
                        ORDER BY definition_id LIMIT ?4
                    )
                )) hit
            )
            SELECT h.ordinal, h.dictionary_id, h.title, h.position, h.rank,
                   d.id, d.term, d.reading, CASE WHEN h.rank < ?4 THEN d.text ELSE '' END, h.alias,
                   CASE WHEN h.rank < ?4 THEN d.structured_pos ELSE '' END,
                   CASE WHEN h.rank < ?4 AND d.structured_pos IS NULL THEN d.inflection_tags ELSE '' END
            FROM hits h JOIN definitions d ON d.id = h.definition_id
            WHERE h.rank <= ?4 ORDER BY h.ordinal, h.rank
            """) { statement in
            try Database.bind(payload, to: 1, in: statement)
            try Database.bind(profile, to: 2, in: statement)
            try Database.bind(revision, to: 3, in: statement)
            try Database.bind(Int64(limit + 1), to: 4, in: statement)
            try Database.bind(packLanguage ?? "", to: 5, in: statement)
            try Database.bind(exactRevision, to: 6, in: statement)

            var rows: [IndexKey: [IndexRow]] = [:]
            var saturated: Set<IndexKey> = []
            var count = 0
            var bytes = 0
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                try Task.checkCancellation()
                let key = keys[Int(sqlite3_column_int64(statement, 0))]
                let size = Int(sqlite3_column_bytes(statement, 8)) + Int(sqlite3_column_bytes(statement, 10))
                    + Int(sqlite3_column_bytes(statement, 11))
                if Int(sqlite3_column_int(statement, 4)) > limit || count >= 8_192 || size > 8_388_608 - bytes {
                    saturated.insert(key)
                } else {
                    let id = sqlite3_column_int64(statement, 5)
                    let reading = Database.text(statement, 7)
                    let entry = DictionaryEntry(id: Self.sortableID(id), headword: Database.text(statement, 6),
                                                reading: reading.isEmpty ? nil : reading,
                                                senses: [Sense(Database.text(statement, 8))])
                    let kind: MatchKind = key.lane == .reading ? .reading
                        : (sqlite3_column_int(statement, 9) == 1 ? .alias : .direct)
                    let evidence: StructuredPartOfSpeech?
                    if key.language == "en" || (key.language == "ja" && japaneseVoiceEvidence) {
                        evidence = sqlite3_column_type(statement, 10) == SQLITE_NULL
                            ? Self.legacyPart(Database.text(statement, 11))
                            : Self.parts(Database.text(statement, 10), language: key.language)
                    } else {
                        evidence = nil
                    }
                    rows[key, default: []].append(IndexRow(
                        dictionaryID: Self.sortableID(sqlite3_column_int64(statement, 1)),
                        title: Database.text(statement, 2), priority: Int(sqlite3_column_int64(statement, 3)),
                        kind: kind, entry: entry,
                        structuredPartOfSpeech: key.language == "en" ? evidence : nil,
                        japaneseVoicePartOfSpeech: key.language == "ja" ? evidence : nil
                    ))
                    count += 1
                    bytes += size
                }
                step = sqlite3_step(statement)
            }
            try Database.check(step, SQLITE_DONE)
            return IndexBatch(rows: rows, saturated: saturated)
        }
    }

    private static func parts(_ labels: String, language: String) -> StructuredPartOfSpeech? {
        guard (language == "en" || language == "ja"), !labels.isEmpty else { return nil }
        var parts: Set<PartOfSpeech> = []
        var japaneseVerbClasses: Set<JapaneseVerbClass> = []
        var hasUnrecognizedLabels = false
        for label in labels.lowercased().split(whereSeparator: \.isWhitespace) {
            if language == "ja", let verbClass = japaneseVerbClass(label) {
                parts.insert(.verb)
                japaneseVerbClasses.insert(verbClass)
                continue
            }
            switch label {
            case "v", "v.", "verb": parts.insert(.verb)
            case "n", "n.", "noun": parts.insert(.noun)
            case "adj", "adj.", "adjective": parts.insert(.adjective)
            case "adv", "adv.", "adverb": parts.insert(.adverb)
            case "adj-i", "adj-ix", "adj-na", "adj-no", "adj-pn", "adj-t":
                if language == "ja" { parts.insert(.adjective) } else { hasUnrecognizedLabels = true }
            default: hasUnrecognizedLabels = true
            }
        }
        guard !parts.isEmpty else { return nil }
        return StructuredPartOfSpeech(parts: parts, hasUnrecognizedLabels: hasUnrecognizedLabels,
                                      japaneseVerbClasses: japaneseVerbClasses)
    }

    private static func japaneseVerbClass(_ label: Substring) -> JapaneseVerbClass? {
        switch label {
        case "v1", "v1-s", "ichidan":
            return .ichidan
        case "v5", "v5aru", "v5b", "v5g", "v5k", "v5k-s", "v5m", "v5n",
             "v5r", "v5r-i", "v5s", "v5t", "v5u", "v5u-s", "v5uru", "godan":
            return .godan
        case "vk", "vs", "vs-i", "vs-s", "vs-c", "vz":
            return .irregular
        default:
            return nil
        }
    }

    private static func legacyPart(_ labels: String) -> StructuredPartOfSpeech? {
        guard labels.utf8.count <= 1_024 else { return nil }
        let tokens = Set(labels.split(whereSeparator: \.isWhitespace))
        // Old rows may have come from either rules or display tags. Only a full,
        // unambiguous POS label says enough about the sense without that provenance.
        guard tokens.count == 1, let token = tokens.first else { return nil }
        let part: PartOfSpeech
        switch token {
        case "verb": part = .verb
        case "noun": part = .noun
        case "adjective": part = .adjective
        case "adverb": part = .adverb
        default: return nil
        }
        return StructuredPartOfSpeech(parts: [part], hasUnrecognizedLabels: false)
    }

    private static func sortableID(_ id: Int64) -> String {
        String(format: "%019lld", id)
    }
}
