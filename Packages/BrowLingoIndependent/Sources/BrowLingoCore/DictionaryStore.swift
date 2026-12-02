import Foundation

public enum DictionaryImportError: Error, Equatable {
    case payloadTooLarge
    case unsupportedFormat
    case unsupportedVersion(Int)
    case corruptJSON
    case invalidAttachmentInventory
    case corruptSnapshot
}

public struct DictionaryImportReceipt: Sendable {
    public let dictionaryID: String
    public let generations: Generations
    public let missingAttachmentIDs: [String]
    public let didChange: Bool
}

/// Version 2 is the native, data-only exchange format for this package.
public struct DictionaryArchive: Codable, Sendable {
    public let schemaVersion: Int
    public let dictionary: LocalDictionary

    public init(dictionary: LocalDictionary) {
        self.schemaVersion = 2
        self.dictionary = dictionary
    }
}

private struct ArchiveHeader: Decodable { let schemaVersion: Int? }

/// This legacy format was designed for this milestone. It represents plain dictionary data
/// and provides a documented integration conversion target for older app-specific archives.
private struct LegacyArchive: Decodable {
    let id: String
    let title: String
    let language: String
    let entries: [Row]

    struct Row: Decodable {
        let id: String
        let word: String
        let reading: String?
        let pos: PartOfSpeech?
        let definitions: [String]
    }

    var dictionary: LocalDictionary {
        LocalDictionary(id: id, title: title, language: language, entries: entries.map { row in
            DictionaryEntry(id: row.id, headword: row.word, reading: row.reading,
                            partOfSpeech: row.pos, senses: row.definitions.map { Sense($0) })
        })
    }
}

private struct StoredState: Codable {
    let version: Int
    var dictionaries: [LocalDictionary]
    var settings: LookupSettings
    var generations: Generations

    init() {
        version = 1
        dictionaries = []
        settings = .init()
        generations = Generations(dictionaries: 0, settings: 0)
    }
}

/// Retain one store actor per storage URL. Give it a dedicated dictionary-state file.
/// Study records and attachment files have their own owners and paths.
public actor LocalDictionaryStore {
    private static let archiveBytes = 64 * 1_024 * 1_024
    private static let stateBytes = 128 * 1_024 * 1_024
    private let rules: LanguageRules
    private let storageURL: URL?
    private var state: StoredState
    private var index: MemoryIndex

    public init(rules: LanguageRules, storageURL: URL? = nil) throws {
        var state = StoredState()
        if let storageURL {
            do {
                let file = try FileHandle(forReadingFrom: storageURL)
                defer { try? file.close() }
                var data = Data()
                while data.count <= Self.stateBytes {
                    let size = min(1_048_576, Self.stateBytes + 1 - data.count)
                    guard let block = try file.read(upToCount: size), !block.isEmpty else { break }
                    data.append(block)
                }
                guard data.count <= Self.stateBytes,
                      let restored = try? JSONDecoder().decode(StoredState.self, from: data),
                      restored.version == 1 else { throw DictionaryImportError.corruptSnapshot }
                state = restored
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // First launch. A damaged existing snapshot propagates an error.
            }
        }
        self.rules = rules
        self.storageURL = storageURL
        self.index = try MemoryIndex(dictionaries: state.dictionaries, rules: rules)
        self.state = state
    }

    public func snapshot() -> LookupEngine {
        LookupEngine(generations: state.generations, settings: state.settings, rules: rules, index: index)
    }

    public func importDictionary(_ payload: Data,
                                 availableAttachmentIDs: Set<String> = []) throws -> DictionaryImportReceipt {
        guard payload.count <= Self.archiveBytes else { throw DictionaryImportError.payloadTooLarge }
        guard availableAttachmentIDs.count <= Limits.maxAttachments,
              availableAttachmentIDs.allSatisfy({ !$0.isEmpty && $0.utf8.prefix(257).count <= 256 }) else {
            throw DictionaryImportError.invalidAttachmentInventory
        }
        let decoded = try Self.decode(payload)
        // Validate incoming data before scanning attachments or committing a new snapshot.
        try MemoryIndex.validate([decoded])
        let attachmentIDs = Set(decoded.entries.flatMap(\.senses).flatMap(\.attachmentIDs))
        guard attachmentIDs.count <= Limits.maxAttachments else {
            throw DictionaryImportError.invalidAttachmentInventory
        }
        let missing = attachmentIDs.subtracting(availableAttachmentIDs).sorted()
        var dictionaries = state.dictionaries
        if let position = dictionaries.firstIndex(where: { $0.id == decoded.id }) {
            let prior = dictionaries[position]
            let effective = LocalDictionary(id: decoded.id, title: decoded.title, language: decoded.language,
                priority: prior.priority, enabled: prior.enabled, entries: decoded.entries)
            if effective == prior {
                return DictionaryImportReceipt(dictionaryID: prior.id, generations: state.generations,
                                               missingAttachmentIDs: missing, didChange: false)
            }
            dictionaries[position] = effective
        } else {
            dictionaries.append(decoded)
        }
        try commitDictionaries(dictionaries)
        return DictionaryImportReceipt(dictionaryID: decoded.id, generations: state.generations,
                                       missingAttachmentIDs: missing, didChange: true)
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, dictionaryID: String) throws -> Generations {
        guard let position = state.dictionaries.firstIndex(where: { $0.id == dictionaryID }) else {
            throw LookupError.invalidDictionary("unknown dictionary")
        }
        let dictionary = state.dictionaries[position]
        guard dictionary.enabled != enabled else { return state.generations }
        var dictionaries = state.dictionaries
        dictionaries[position] = dictionary.withEnabled(enabled)
        try commitDictionaries(dictionaries)
        return state.generations
    }

    @discardableResult
    public func setPriority(_ priority: Int, dictionaryID: String) throws -> Generations {
        guard let position = state.dictionaries.firstIndex(where: { $0.id == dictionaryID }) else {
            throw LookupError.invalidDictionary("unknown dictionary")
        }
        let dictionary = state.dictionaries[position]
        guard dictionary.priority != priority else { return state.generations }
        var dictionaries = state.dictionaries
        dictionaries[position] = LocalDictionary(id: dictionary.id, title: dictionary.title,
            language: dictionary.language, priority: priority, enabled: dictionary.enabled,
            entries: dictionary.entries)
        try commitDictionaries(dictionaries)
        return state.generations
    }

    @discardableResult
    public func updateSettings(_ settings: LookupSettings) throws -> Generations {
        guard state.settings != settings else { return state.generations }
        var next = state
        next.settings = settings
        next.generations = Generations(dictionaries: state.generations.dictionaries,
                                       settings: try Self.increment(state.generations.settings))
        try persist(next)
        state = next
        return state.generations
    }

    private static func decode(_ data: Data) throws -> LocalDictionary {
        guard let first = data.first(where: { ![9, 10, 13, 32].contains($0) }) else {
            throw DictionaryImportError.corruptJSON
        }
        guard first == 123 else { throw DictionaryImportError.unsupportedFormat }
        let decoder = JSONDecoder()
        let header: ArchiveHeader
        do {
            header = try decoder.decode(ArchiveHeader.self, from: data)
        } catch {
            throw DictionaryImportError.corruptJSON
        }
        guard let version = header.schemaVersion else { throw DictionaryImportError.unsupportedFormat }
        switch version {
        case 1:
            guard let legacy = try? decoder.decode(LegacyArchive.self, from: data) else {
                throw DictionaryImportError.corruptJSON
            }
            return legacy.dictionary
        case 2:
            guard let archive = try? decoder.decode(DictionaryArchive.self, from: data) else {
                throw DictionaryImportError.corruptJSON
            }
            return archive.dictionary
        default:
            throw DictionaryImportError.unsupportedVersion(version)
        }
    }

    private func commitDictionaries(_ dictionaries: [LocalDictionary]) throws {
        let stagedIndex = try MemoryIndex(dictionaries: dictionaries, rules: rules)
        var next = state
        next.dictionaries = dictionaries
        next.generations = Generations(dictionaries: try Self.increment(state.generations.dictionaries),
                                       settings: state.generations.settings)
        try persist(next)
        state = next
        index = stagedIndex
    }

    private func persist(_ next: StoredState) throws {
        guard let storageURL else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(next)
        guard data.count <= Self.stateBytes else { throw DictionaryImportError.payloadTooLarge }
        try data.write(to: storageURL, options: .atomic)
    }

    private static func increment(_ generation: UInt64) throws -> UInt64 {
        guard generation < UInt64.max else { throw LookupError.generationExhausted }
        return generation + 1
    }
}
