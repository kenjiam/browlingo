import Foundation

public struct IndexKey: Hashable, Sendable {
    public enum Lane: String, Hashable, Sendable { case surface, reading, referenceTarget, metadata, gloss }
    public let language: String
    public let term: String
    public let lane: Lane
    public let dictionaryID: String?

    public init(language: String, term: String, lane: Lane, dictionaryID: String? = nil) {
        self.language = language
        self.term = term
        self.lane = lane
        self.dictionaryID = dictionaryID
    }
}

public enum JapaneseVerbClass: String, Decodable, Hashable, Sendable {
    case ichidan, godan, irregular
}

public struct StructuredPartOfSpeech: Sendable {
    public let parts: Set<PartOfSpeech>
    public let hasUnrecognizedLabels: Bool
    public let japaneseVerbClasses: Set<JapaneseVerbClass>

    public init(parts: Set<PartOfSpeech>, hasUnrecognizedLabels: Bool,
                japaneseVerbClasses: Set<JapaneseVerbClass> = []) {
        self.parts = parts
        self.hasUnrecognizedLabels = hasUnrecognizedLabels
        self.japaneseVerbClasses = japaneseVerbClasses
    }
}

public struct IndexRow: Sendable {
    public let source: DictionarySource
    public let priority: Int
    public let kind: MatchKind
    public let entry: DictionaryEntry
    public let structuredPartOfSpeech: StructuredPartOfSpeech?
    /// Additional evidence used only by the Japanese verb-voice derivation.
    public let japaneseVoicePartOfSpeech: StructuredPartOfSpeech?

    public init(dictionaryID: String, title: String, priority: Int, kind: MatchKind,
                entry: DictionaryEntry, structuredPartOfSpeech: StructuredPartOfSpeech? = nil,
                japaneseVoicePartOfSpeech: StructuredPartOfSpeech? = nil) {
        self.source = DictionarySource(dictionaryID: dictionaryID, title: title, entryID: entry.id)
        self.priority = priority
        self.kind = kind
        self.entry = entry
        self.structuredPartOfSpeech = structuredPartOfSpeech
        self.japaneseVoicePartOfSpeech = japaneseVoicePartOfSpeech
    }
}

public struct IndexBatch: Sendable {
    public let rows: [IndexKey: [IndexRow]]
    public let saturated: Set<IndexKey>

    public init(rows: [IndexKey: [IndexRow]], saturated: Set<IndexKey> = []) {
        self.rows = rows
        self.saturated = saturated
    }
}

/// A frozen, local snapshot. For each supplied key, return up to rowLimit rows sorted by
/// match kind, ascending dictionary priority, dictionary ID and entry ID.
/// Mark keys with omitted rows as saturated. A missing key means zero rows.
public protocol LookupIndex: Sendable {
    func lookup(_ keys: [IndexKey], rowLimit: Int) -> IndexBatch
}

public struct MemoryIndex: LookupIndex {
    private let buckets: [IndexKey: [IndexRow]]
    private let saturated: Set<IndexKey>

    public init(dictionaries: [LocalDictionary], rules: LanguageRules) throws {
        try Self.validate(dictionaries)
        var buckets: [IndexKey: [IndexRow]] = [:]
        var saturated: Set<IndexKey> = []
        let ordered = dictionaries.filter(\.enabled).sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.id < $1.id
        }

        func add(_ key: IndexKey, row: IndexRow) {
            guard !key.term.isEmpty, key.term.utf8.count <= Limits.termBytes else { return }
            // Direct rows are indexed before alias rows. Within a kind, insertion order
            // already follows the public index ordering.
            guard (buckets[key]?.count ?? 0) < Limits.rowsPerKey else {
                saturated.insert(key)
                return
            }
            buckets[key, default: []].append(row)
        }

        for dictionary in ordered {
            for entry in dictionary.entries.sorted(by: { $0.id < $1.id }) {
                let language = dictionary.language
                let normalized = rules.key(entry.headword, language: language)
                let hasLexicalContent = !entry.senses.isEmpty || entry.reference != nil
                let row = IndexRow(dictionaryID: dictionary.id, title: dictionary.title,
                                   priority: dictionary.priority, kind: .direct, entry: entry)
                if hasLexicalContent {
                    add(IndexKey(language: language, term: normalized, lane: .surface), row: row)
                    add(IndexKey(language: language, term: normalized, lane: .referenceTarget,
                                 dictionaryID: dictionary.id), row: row)
                    if let reading = entry.reading {
                        let readRow = IndexRow(dictionaryID: dictionary.id, title: dictionary.title,
                                               priority: dictionary.priority, kind: .reading, entry: entry)
                        add(IndexKey(language: language, term: rules.readingKey(reading, language: language),
                                     lane: .reading), row: readRow)
                    }
                }
                if !entry.senses.isEmpty {
                    let glossRow = IndexRow(dictionaryID: dictionary.id, title: dictionary.title,
                                            priority: dictionary.priority, kind: .gloss, entry: entry)
                    var used: Set<String> = []
                    for sense in entry.senses where sense.gloss.utf8.count <= Limits.termBytes {
                        let gloss = rules.key(sense.gloss, language: language)
                        if used.insert(gloss).inserted {
                            add(IndexKey(language: language, term: gloss, lane: .gloss), row: glossRow)
                        }
                    }
                }
                if entry.frequency != nil || entry.pronunciation != nil {
                    add(IndexKey(language: language, term: normalized, lane: .metadata), row: row)
                }
            }
        }
        for dictionary in ordered {
            let language = dictionary.language
            for entry in dictionary.entries.sorted(by: { $0.id < $1.id })
                where !entry.senses.isEmpty || entry.reference != nil {
                var used = Set([rules.key(entry.headword, language: language)])
                let row = IndexRow(dictionaryID: dictionary.id, title: dictionary.title,
                                   priority: dictionary.priority, kind: .alias, entry: entry)
                for alias in entry.aliases {
                    let term = rules.key(alias, language: language)
                    if used.insert(term).inserted {
                        add(IndexKey(language: language, term: term, lane: .surface), row: row)
                    }
                }
            }
        }
        self.buckets = buckets
        self.saturated = saturated
    }

    public func lookup(_ keys: [IndexKey], rowLimit: Int) -> IndexBatch {
        var rows: [IndexKey: [IndexRow]] = [:]
        var truncated: Set<IndexKey> = []
        let limit = max(0, min(rowLimit, Limits.rowsPerKey))
        for key in keys {
            guard let bucket = buckets[key] else { continue }
            rows[key] = Array(bucket.prefix(limit))
            if bucket.count > limit || saturated.contains(key) { truncated.insert(key) }
        }
        return IndexBatch(rows: rows, saturated: truncated)
    }

    private static func bounded(_ value: String, bytes: Int, empty: Bool = false) -> Bool {
        (empty || !value.isEmpty) && value.utf8.prefix(bytes + 1).count <= bytes
    }

    static func validate(_ dictionaries: [LocalDictionary]) throws {
        guard dictionaries.count <= Limits.maxDictionaries else {
            throw LookupError.invalidDictionary("dictionary count")
        }
        var dictionaryIDs: Set<String> = []
        var total = 0
        for dictionary in dictionaries {
            guard bounded(dictionary.id, bytes: 128), bounded(dictionary.title, bytes: 256),
                  LanguageRules.validID(dictionary.language),
                  dictionaryIDs.insert(dictionary.id).inserted,
                  dictionary.entries.count <= Limits.maxEntries - total else {
                throw LookupError.invalidDictionary("dictionary header, duplicate ID or entry count")
            }
            total += dictionary.entries.count
            var entryIDs: Set<String> = []
            for entry in dictionary.entries {
                guard bounded(entry.id, bytes: 128), entryIDs.insert(entry.id).inserted,
                      bounded(entry.headword, bytes: Limits.termBytes), entry.aliases.count <= 16,
                      entry.aliases.allSatisfy({ bounded($0, bytes: Limits.termBytes) }),
                      entry.reading.map({ bounded($0, bytes: Limits.maxReadingBytes) }) ?? true,
                      entry.pronunciation.map({ bounded($0, bytes: 1_024) }) ?? true,
                      entry.frequency.map({ $0 >= 0 }) ?? true, entry.senses.count <= 32 else {
                    throw LookupError.invalidDictionary("entry header, duplicate ID or field bounds")
                }
                if let reference = entry.reference {
                    guard bounded(reference.headword, bytes: Limits.termBytes),
                          bounded(reference.explanation, bytes: 512, empty: true),
                          reference.dictionaryID.map({ bounded($0, bytes: 128) }) ?? true else {
                        throw LookupError.invalidDictionary("reference fields")
                    }
                }
                for sense in entry.senses {
                    guard bounded(sense.gloss, bytes: 4_096), sense.tags.count <= 16,
                          sense.tags.allSatisfy({ bounded($0, bytes: 128) }),
                          sense.attachmentIDs.count <= 16,
                          sense.attachmentIDs.allSatisfy({ bounded($0, bytes: 256) }) else {
                        throw LookupError.invalidDictionary("sense fields")
                    }
                }
            }
        }
    }
}
