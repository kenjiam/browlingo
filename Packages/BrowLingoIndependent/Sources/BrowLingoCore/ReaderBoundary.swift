import Foundation

public struct ReaderSelectionID: Hashable, Sendable {
    public let documentID: String
    public let revision: UInt64
    public let unitID: String

    public init(_ source: SourceText) {
        documentID = source.documentID
        revision = source.revision
        unitID = source.unitID
    }

    init(_ result: LookupResult) {
        documentID = result.documentID
        revision = result.documentRevision
        unitID = result.unitID
    }
}

public struct LookupTicket: Equatable, Sendable {
    fileprivate let gate: UUID
    fileprivate let serial: UInt64
    fileprivate let requestID: UUID
    fileprivate let source: ReaderSelectionID
    fileprivate let generations: Generations
}

/// Own alongside the UI. Begin/invalidate when a request, content revision or generation
/// changes. Apply results synchronously inside the guarded main-actor closure.
@MainActor
public final class LookupPresentationGate {
    private var identity = UUID()
    private var serial: UInt64 = 0
    private var latest: LookupTicket?

    public init() {}

    public func begin(_ request: LookupRequest) -> LookupTicket {
        if serial == UInt64.max {
            identity = UUID()
            serial = 0
        }
        serial += 1
        let ticket = LookupTicket(gate: identity, serial: serial, requestID: request.requestID,
                                  source: ReaderSelectionID(request.source), generations: request.generations)
        latest = ticket
        return ticket
    }

    public func invalidate() { latest = nil }

    @discardableResult
    public func present(_ result: LookupResult, for ticket: LookupTicket,
                        apply: (LookupResult) -> Void) -> Bool {
        guard latest == ticket, result.requestID == ticket.requestID,
              result.generations == ticket.generations,
              ReaderSelectionID(result) == ticket.source else { return false }
        latest = nil
        apply(result)
        return true
    }
}

public struct StudyQuote: Codable, Hashable, Sendable {
    public let documentID: String
    public let documentRevision: UInt64
    public let unitID: String
    public let match: LocatedText
    public let context: LocatedText?
    public let headword: String
    public let reading: String?
    public let sense: Sense
    public let source: DictionarySource

    public init?(result: LookupResult, rank: Int) {
        guard let selected = result.candidates.first(where: { $0.rank == rank }) else { return nil }
        documentID = result.documentID
        documentRevision = result.documentRevision
        unitID = result.unitID
        match = selected.range
        context = result.context
        headword = selected.headword
        reading = selected.reading
        sense = selected.sense
        source = selected.source
    }
}
