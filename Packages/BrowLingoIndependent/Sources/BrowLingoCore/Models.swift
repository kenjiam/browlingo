import Foundation

public struct TextSpan: Codable, Hashable, Sendable {
    public let start: Int
    public let end: Int

    public init(_ start: Int, _ end: Int) {
        self.start = start
        self.end = end
    }

    var length: Int { end - start }
    func contains(_ offset: Int) -> Bool { offset >= start && offset < end }
}

public enum LookupEntryPoint: Hashable, Sendable {
    case tap(originalUTF16: Int)
    case selection(original: TextSpan)
    case field
}

public enum DocumentKind: String, Codable, CaseIterable, Sendable {
    case web, pdfText, pdfOCR, epub, imageOCR, subtitles, searchField, definition
}

public struct SourceText: Hashable, Sendable {
    public let documentID: String
    public let revision: UInt64
    public let unitID: String
    public let kind: DocumentKind
    public let original: String
    public let visibleRuns: [TextSpan]?

    public init(documentID: String, revision: UInt64, unitID: String,
                kind: DocumentKind, original: String, visibleRuns: [TextSpan]? = nil) {
        self.documentID = documentID
        self.revision = revision
        self.unitID = unitID
        self.kind = kind
        self.original = original
        self.visibleRuns = visibleRuns
    }

    public static func field(_ text: String) -> Self {
        SourceText(documentID: "field", revision: 0, unitID: "field",
                   kind: .searchField, original: text)
    }
}

public struct Generations: Codable, Hashable, Sendable {
    public let dictionaries: UInt64
    public let settings: UInt64

    public init(dictionaries: UInt64, settings: UInt64) {
        self.dictionaries = dictionaries
        self.settings = settings
    }
}

public struct LookupRequest: Sendable {
    public let requestID: UUID
    public let languages: [String]
    public let source: SourceText
    public let entryPoint: LookupEntryPoint
    public let generations: Generations
    public let requestedReading: String?

    public init(languages: [String], source: SourceText, entryPoint: LookupEntryPoint,
                generations: Generations, requestedReading: String? = nil,
                requestID: UUID = UUID()) {
        self.requestID = requestID
        self.languages = languages
        self.source = source
        self.entryPoint = entryPoint
        self.generations = generations
        self.requestedReading = requestedReading
    }
}

public struct LookupSettings: Codable, Equatable, Sendable {
    public let enforcePartOfSpeech: Bool
    public let candidateLimit: Int

    public init(enforcePartOfSpeech: Bool = true, candidateLimit: Int = 24) {
        self.enforcePartOfSpeech = enforcePartOfSpeech
        self.candidateLimit = candidateLimit
    }
}

public enum PartOfSpeech: String, Codable, Hashable, Sendable {
    case noun, verb, adjective, adverb, phrase, other
}

public struct StructuredPartOfSpeech: Codable, Hashable, Sendable {
    public let parts: Set<PartOfSpeech>
    public let hasUnrecognizedLabels: Bool

    public init(parts: Set<PartOfSpeech>, hasUnrecognizedLabels: Bool) {
        self.parts = parts
        self.hasUnrecognizedLabels = hasUnrecognizedLabels
    }
}

public struct Sense: Codable, Hashable, Sendable {
    public let gloss: String
    public let tags: [String]
    public let attachmentIDs: [String]

    public init(_ gloss: String, tags: [String] = [], attachmentIDs: [String] = []) {
        self.gloss = gloss
        self.tags = tags
        self.attachmentIDs = attachmentIDs
    }
}

public struct DictionaryReference: Codable, Hashable, Sendable {
    public let headword: String
    public let explanation: String
    public let dictionaryID: String?
    public let partOfSpeech: PartOfSpeech?

    public init(_ headword: String, explanation: String, dictionaryID: String? = nil,
                partOfSpeech: PartOfSpeech? = nil) {
        self.headword = headword
        self.explanation = explanation
        self.dictionaryID = dictionaryID
        self.partOfSpeech = partOfSpeech
    }
}

public struct DictionaryEntry: Codable, Hashable, Sendable {
    public let id: String
    public let headword: String
    public let reading: String?
    public let aliases: [String]
    public let partOfSpeech: PartOfSpeech?
    public let structuredPartOfSpeech: StructuredPartOfSpeech?
    public let senses: [Sense]
    public let reference: DictionaryReference?
    public let frequency: Int?
    public let pronunciation: String?

    public init(id: String, headword: String, reading: String? = nil, aliases: [String] = [],
                partOfSpeech: PartOfSpeech? = nil, senses: [Sense] = [],
                reference: DictionaryReference? = nil, frequency: Int? = nil,
                pronunciation: String? = nil, structuredPartOfSpeech: StructuredPartOfSpeech? = nil) {
        self.id = id
        self.headword = headword
        self.reading = reading
        self.aliases = aliases
        self.partOfSpeech = partOfSpeech
        self.structuredPartOfSpeech = structuredPartOfSpeech
        self.senses = senses
        self.reference = reference
        self.frequency = frequency
        self.pronunciation = pronunciation
    }
}

public struct LocalDictionary: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let language: String
    public let priority: Int
    public let enabled: Bool
    public let entries: [DictionaryEntry]

    public init(id: String, title: String, language: String, priority: Int = 0,
                enabled: Bool = true, entries: [DictionaryEntry]) {
        self.id = id
        self.title = title
        self.language = language
        self.priority = priority
        self.enabled = enabled
        self.entries = entries
    }

    func withEnabled(_ enabled: Bool) -> Self {
        LocalDictionary(id: id, title: title, language: language, priority: priority,
                        enabled: enabled, entries: entries)
    }
}

public struct DictionarySource: Codable, Hashable, Sendable {
    public let dictionaryID: String
    public let title: String
    public let entryID: String
}

public struct EntryMetadata: Codable, Hashable, Sendable {
    public let source: DictionarySource
    public let frequency: Int?
    public let pronunciation: String?
}

public enum MatchKind: Int, Codable, Comparable, Sendable {
    case direct, alias, reading, morphology, reference, gloss

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct MatchEvidence: Codable, Hashable, Sendable {
    public let kind: MatchKind
    public let steps: [String]
    public let expectedPartOfSpeech: PartOfSpeech?
    public let referenceSources: [DictionarySource]
}

public struct LocatedText: Codable, Hashable, Sendable {
    public let visible: String
    public let original: TextSpan
    public let segments: [TextSpan]
}

public struct LookupCandidate: Codable, Hashable, Sendable {
    public let rank: Int
    public let language: String
    public let range: LocatedText
    public let headword: String
    public let reading: String?
    public let partOfSpeech: PartOfSpeech?
    public let sense: Sense
    public let source: DictionarySource
    public let equivalentSources: [DictionarySource]
    public let evidence: [MatchEvidence]
    public let metadata: [EntryMetadata]
}

public struct LookupResult: Codable, Sendable {
    public let requestID: UUID
    public let generations: Generations
    public let documentID: String
    public let documentRevision: UInt64
    public let unitID: String
    public let context: LocatedText?
    public let candidates: [LookupCandidate]
    public let isTruncated: Bool
}

public enum LookupError: Error, Equatable {
    case staleGeneration
    case sourceTooLarge
    case invalidProjection
    case invalidAnchor
    case invalidLanguages
    case readingTooLarge
    case invalidDictionary(String)
    case invalidRules(String)
    case generationExhausted
}

enum Limits {
    static let sourceBytes = 32_768
    static let sourceGraphemes = 1_024
    static let maxRuns = 256
    static let maxLanguages = 8
    static let maxReadingBytes = 256
    static let termBytes = 512
    static let spanGraphemes = 32
    static let maxSpans = 80
    static let maxProbes = 768
    static let rowsPerKey = 128
    static let termsPerSpan = 24
    static let maxReferences = 3
    static let maxReferenceTasks = 1_024
    static let maxWorkHits = 8_192
    static let maxWorkSenses = 8_192
    static let maxEvidence = 12
    static let maxResults = 100
    static let maxDictionaries = 32
    static let maxEntries = 500_000
    static let maxAttachments = 4_096
}
