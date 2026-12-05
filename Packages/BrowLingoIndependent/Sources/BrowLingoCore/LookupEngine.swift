import Foundation

public struct LookupEngine: Sendable {
    public let generations: Generations
    public let settings: LookupSettings
    private let rules: LanguageRules
    private let index: any LookupIndex

    public init(generations: Generations, settings: LookupSettings = .init(),
                rules: LanguageRules, index: any LookupIndex) {
        self.generations = generations
        self.settings = settings
        self.rules = rules
        self.index = index
    }

    public init(generations: Generations, settings: LookupSettings = .init(),
                rules: LanguageRules, dictionaries: [LocalDictionary]) throws {
        try self.init(generations: generations, settings: settings, rules: rules,
                      index: MemoryIndex(dictionaries: dictionaries, rules: rules))
    }

    private struct Probe {
        let key: IndexKey
        let span: TextSpan
        let languageOrder: Int
        let derivation: LanguageRules.Derivation?
    }

    private struct Hit {
        let row: IndexRow
        let evidence: MatchEvidence
        let language: String
        let languageOrder: Int
        let span: TextSpan
        let glossKey: String?
        let partCompatibility: PartCompatibility
        let verbClass: JapaneseVerbClass?
    }

    private enum PartCompatibility { case compatible, unknown, incompatible }

    private struct Pending {
        let hit: Hit
        let reference: DictionaryReference
        let seen: Set<DictionarySource>
        let key: IndexKey
    }

    private struct SenseKey: Hashable {
        let span: TextSpan
        let language: String
        let dictionaryID: String
        let headword: String
        let reading: String?
        let part: PartOfSpeech?
        let sense: Sense
    }

    private struct Group {
        var hit: Hit
        let sense: Sense
        let readingMatch: Bool
        var evidence: [MatchEvidence]
        var equivalents: [DictionarySource]
    }

    private struct RangeOrder {
        let readingMatch: Bool
        let size: Int
        let start: Int
    }

    public func lookup(_ request: LookupRequest, morphologyLanguages: Set<String>? = nil) throws -> LookupResult {
        guard generations == request.generations else { throw LookupError.staleGeneration }
        guard (1...Limits.maxLanguages).contains(request.languages.count),
              request.languages.allSatisfy(LanguageRules.validID),
              Set(request.languages).count == request.languages.count else {
            throw LookupError.invalidLanguages
        }
        guard request.requestedReading.map({ $0.utf8.prefix(Limits.maxReadingBytes + 1).count
            <= Limits.maxReadingBytes }) ?? true else { throw LookupError.readingTooLarge }

        let projection = try TextProjection(request.source)
        var isTruncated = false
        let anchor: Int?
        let explicit: SpanBatch?
        let useGloss: Bool
        switch request.entryPoint {
        case let .tap(original):
            anchor = try projection.tap(original)
            explicit = nil
            useGloss = false
        case let .selection(original):
            anchor = nil
            explicit = WordSpans.explicit(try projection.selection(original), in: projection)
            useGloss = false
        case .field:
            anchor = nil
            explicit = WordSpans.explicit(TextSpan(0, projection.characters.count), in: projection)
            useGloss = true
        }

        var surfaceProbes: [Probe] = []
        var secondaryProbes: [Probe] = []
        var derivations: [Probe] = []
        var supplementalReadings: [Probe] = []
        var supplementalVoiceSpans: Set<TextSpan> = []
        var probeKeys: [IndexKey] = []
        var probeKeySet: Set<IndexKey> = []

        func append(_ probe: Probe, to output: inout [Probe]) {
            guard output.count < Limits.maxProbes else { isTruncated = true; return }
            output.append(probe)
        }

        for (order, language) in request.languages.enumerated() {
            let morphologyEnabled = morphologyLanguages?.contains(language) != false
            let voiceEnabled = morphologyEnabled && language == "ja" && rules.hasJapaneseVoiceRules
            let spanBatch: SpanBatch
            if let explicit {
                spanBatch = explicit
            } else if let anchor {
                spanBatch = WordSpans.around(anchor, in: projection.characters,
                                             unspaced: rules.isUnspaced(language),
                                             voiceEnding: voiceEnabled ? rules.voiceEndingMatcher(for: language) : nil)
            } else {
                continue
            }
            isTruncated = isTruncated || spanBatch.truncated
            supplementalVoiceSpans.formUnion(spanBatch.voiceSpans)
            for (position, span) in (spanBatch.spans + spanBatch.voiceSpans).enumerated() {
                let supplemental = position >= spanBatch.spans.count
                let surface = projection.string(span)
                let term = rules.key(surface, language: language)
                guard !term.isEmpty, term.utf8.count <= Limits.termBytes else {
                    isTruncated = isTruncated || !term.isEmpty
                    continue
                }
                append(Probe(key: IndexKey(language: language, term: term, lane: .surface),
                             span: span, languageOrder: order, derivation: nil), to: &surfaceProbes)
                let reading = rules.readingKey(forNormalizedKey: term, language: language)
                if !reading.isEmpty {
                    let probe = Probe(key: IndexKey(language: language, term: reading, lane: .reading),
                                      span: span, languageOrder: order, derivation: nil)
                    if supplemental {
                        supplementalReadings.append(probe)
                    } else {
                        append(probe, to: &secondaryProbes)
                    }
                }
                if useGloss {
                    append(Probe(key: IndexKey(language: language, term: term, lane: .gloss),
                                 span: span, languageOrder: order, derivation: nil), to: &secondaryProbes)
                }
                guard morphologyEnabled else { continue }
                let includeVoice = voiceEnabled && (anchor == nil
                    ? surface.allSatisfy(WordSpans.isVoiceLetter)
                    : spanBatch.voiceWindow?.contains(span) == true)
                let matches = rules.derive(term, language: language, includeVoice: includeVoice, voiceOnly: supplemental)
                isTruncated = isTruncated || matches.count > Limits.termsPerSpan
                for match in matches.prefix(Limits.termsPerSpan) {
                    append(Probe(key: IndexKey(language: language, term: match.term, lane: .surface),
                                 span: span, languageOrder: order, derivation: match), to: &derivations)
                }
            }
        }

        // Admit surface keys for every language before readings, glosses or rewrites.
        let orderedProbes = surfaceProbes + secondaryProbes + derivations
        var admitted: [Probe] = []
        for probe in orderedProbes {
            guard admitted.count < Limits.maxProbes else { isTruncated = true; break }
            admitted.append(probe)
            if probeKeySet.insert(probe.key).inserted { probeKeys.append(probe.key) }
        }

        let initial = index.lookup(probeKeys, rowLimit: Limits.rowsPerKey)
        isTruncated = isTruncated || !initial.saturated.isEmpty
        var hits: [Hit] = []
        var pending: [Pending] = []
        var supportedVoiceSpans: Set<TextSpan> = []

        func accept(_ hit: Hit, seen: Set<DictionarySource>, pending next: inout [Pending]) {
            if !hit.row.entry.senses.isEmpty {
                if hits.count < Limits.maxWorkHits {
                    hits.append(hit)
                } else {
                    isTruncated = true
                }
            }
            guard let reference = hit.row.entry.reference, hit.glossKey == nil else { return }
            guard next.count < Limits.maxReferenceTasks else { isTruncated = true; return }
            let key = IndexKey(language: hit.language,
                               term: rules.key(reference.headword, language: hit.language),
                               lane: .referenceTarget,
                               dictionaryID: reference.dictionaryID ?? hit.row.source.dictionaryID)
            next.append(Pending(hit: hit, reference: reference, seen: seen, key: key))
        }

        func accept(_ probe: Probe, rows: [IndexRow]) {
            for row in rows.prefix(Limits.rowsPerKey) {
                let part = probe.derivation?.part
                let verbClass = probe.derivation?.verbClass
                let compatibility = compatibility(with: part, verbClass: verbClass, row: row)
                guard compatibility != .incompatible else { continue }
                if probe.key.language == "ja", probe.key.lane == .surface,
                   supplementalVoiceSpans.contains(probe.span),
                   !row.entry.senses.isEmpty || row.entry.reference != nil {
                    supportedVoiceSpans.insert(probe.span)
                }
                let kind: MatchKind = probe.derivation == nil ? row.kind : .morphology
                let evidence = MatchEvidence(kind: kind, steps: probe.derivation?.steps ?? [],
                                             expectedPartOfSpeech: part, referenceSources: [])
                let hit = Hit(row: row, evidence: evidence, language: probe.key.language,
                              languageOrder: probe.languageOrder, span: probe.span,
                              glossKey: probe.key.lane == .gloss ? probe.key.term : nil,
                              partCompatibility: compatibility, verbClass: verbClass)
                accept(hit, seen: [row.source], pending: &pending)
            }
        }

        for probe in admitted {
            accept(probe, rows: initial.rows[probe.key] ?? [])
        }

        // A supplemental span exists for the voice search. Check its spelling so an
        // exact form can rank first, and query its reading once its spelling or lemma is found.
        let supportedReadings = supplementalReadings.filter { supportedVoiceSpans.contains($0.span) }
        let extraReadings = supportedReadings.prefix(Limits.maxProbes - admitted.count)
        isTruncated = isTruncated || extraReadings.count < supportedReadings.count
        let extraKeys = extraReadings.map(\.key).filter { probeKeySet.insert($0).inserted }
        let extraBatch = extraKeys.isEmpty ? IndexBatch(rows: [:]) : index.lookup(extraKeys, rowLimit: Limits.rowsPerKey)
        isTruncated = isTruncated || !extraBatch.saturated.isEmpty
        for probe in extraReadings {
            accept(probe, rows: initial.rows[probe.key] ?? extraBatch.rows[probe.key] ?? [])
        }

        for _ in 0..<Limits.maxReferences {
            guard !pending.isEmpty else { break }
            var keys: [IndexKey] = []
            var seenKeys: Set<IndexKey> = []
            for task in pending where seenKeys.insert(task.key).inserted { keys.append(task.key) }
            let batch = index.lookup(keys, rowLimit: Limits.rowsPerKey)
            isTruncated = isTruncated || !batch.saturated.isEmpty
            var next: [Pending] = []
            for task in pending {
                for row in (batch.rows[task.key] ?? []).prefix(Limits.rowsPerKey) {
                    guard !task.seen.contains(row.source) else { continue }
                    let prior = task.hit.evidence
                    let part = task.reference.partOfSpeech ?? prior.expectedPartOfSpeech
                    let verbClass = task.hit.verbClass
                    guard verbClass == nil || part == .verb else { continue }
                    let compatibility = compatibility(with: part, verbClass: verbClass, row: row)
                    guard compatibility != .incompatible else { continue }
                    let referenceStep = task.reference.explanation.isEmpty
                        ? "dictionary-reference" : "dictionary-reference: " + task.reference.explanation
                    let evidence = MatchEvidence(kind: .reference, steps: prior.steps + [referenceStep],
                                                 expectedPartOfSpeech: part,
                                                 referenceSources: prior.referenceSources + [task.hit.row.source])
                    let hit = Hit(row: row, evidence: evidence, language: task.hit.language,
                                  languageOrder: task.hit.languageOrder, span: task.hit.span, glossKey: nil,
                                  partCompatibility: compatibility, verbClass: verbClass)
                    accept(hit, seen: task.seen.union([row.source]), pending: &next)
                }
            }
            pending = next
        }
        isTruncated = isTruncated || !pending.isEmpty

        let readingKeys = request.requestedReading.map { reading in
            Dictionary(uniqueKeysWithValues: request.languages.map {
                ($0, rules.readingKey(reading, language: $0))
            })
        } ?? [:]
        let groups = group(hits, requestedReading: readingKeys, truncated: &isTruncated)
        let ordered = order(groups)
        let limit = max(1, min(settings.candidateLimit, Limits.maxResults))
        isTruncated = isTruncated || ordered.count > limit

        let winners = Array(ordered.prefix(limit))
        let metadata = metadataBatch(winners)
        isTruncated = isTruncated || !metadata.saturated.isEmpty
        var located: [TextSpan: LocatedText] = [:]
        var candidates: [LookupCandidate] = []
        for item in winners {
            let hit = item.hit
            guard let range = located[hit.span] ?? projection.locate(hit.span) else { continue }
            located[hit.span] = range
            let key = metadataKey(hit)
            let extras = (metadata.rows[key] ?? []).prefix(Limits.rowsPerKey).compactMap { row -> EntryMetadata? in
                if let reading = row.entry.reading {
                    guard let selected = hit.row.entry.reading,
                          rules.readingKey(reading, language: hit.language)
                            == rules.readingKey(selected, language: hit.language) else { return nil }
                }
                if let part = row.entry.partOfSpeech, part != hit.row.entry.partOfSpeech { return nil }
                return EntryMetadata(source: row.source, frequency: row.entry.frequency,
                                     pronunciation: row.entry.pronunciation)
            }
            candidates.append(LookupCandidate(rank: candidates.count + 1, language: hit.language,
                range: range, headword: hit.row.entry.headword, reading: hit.row.entry.reading,
                partOfSpeech: hit.row.entry.partOfSpeech, sense: item.sense, source: hit.row.source,
                equivalentSources: item.equivalents.filter { $0 != hit.row.source },
                evidence: item.evidence.sorted(by: Self.betterEvidence), metadata: extras))
        }

        let contextSpan = winners.first?.hit.span ?? anchor.map { TextSpan($0, $0 + 1) }
        return LookupResult(requestID: request.requestID, generations: generations,
                            documentID: request.source.documentID,
                            documentRevision: request.source.revision, unitID: request.source.unitID,
                            context: contextSpan.flatMap { projection.sentence(around: $0) },
                            candidates: candidates, isTruncated: isTruncated)
    }

    private func compatibility(with part: PartOfSpeech?, verbClass: JapaneseVerbClass?,
                               row: IndexRow) -> PartCompatibility {
        guard settings.enforcePartOfSpeech, let part else { return .unknown }
        let structured = verbClass == nil
            ? row.structuredPartOfSpeech : row.japaneseVoicePartOfSpeech ?? row.structuredPartOfSpeech
        if let structured {
            if structured.parts.contains(part) {
                guard let verbClass else { return .compatible }
                if structured.japaneseVerbClasses.contains(verbClass) { return .compatible }
                return structured.hasUnrecognizedLabels || structured.japaneseVerbClasses.isEmpty
                    ? .unknown : .incompatible
            }
            return structured.hasUnrecognizedLabels || structured.parts.isEmpty ? .unknown : .incompatible
        }
        guard let recorded = row.entry.partOfSpeech else { return .unknown }
        guard part == recorded else { return .incompatible }
        return verbClass == nil ? .compatible : .unknown
    }

    private func group(_ hits: [Hit], requestedReading: [String: String],
                       truncated: inout Bool) -> [Group] {
        var groups: [SenseKey: Group] = [:]
        var count = 0
        for hit in hits {
            let entry = hit.row.entry
            let normalizedReading = entry.reading.map { rules.readingKey($0, language: hit.language) }
            let readingMatch = normalizedReading != nil && normalizedReading == requestedReading[hit.language]
            for sense in entry.senses {
                if let term = hit.glossKey, term != rules.key(sense.gloss, language: hit.language) { continue }
                guard count < Limits.maxWorkSenses else {
                    truncated = true
                    return Array(groups.values)
                }
                count += 1
                let key = SenseKey(span: hit.span, language: hit.language,
                    dictionaryID: hit.row.source.dictionaryID, headword: entry.headword,
                    reading: hit.language == "zh" ? normalizedReading : entry.reading,
                    part: entry.partOfSpeech, sense: sense)
                if var existing = groups[key] {
                    if !existing.evidence.contains(hit.evidence) {
                        if existing.evidence.count < Limits.maxEvidence {
                            existing.evidence.append(hit.evidence)
                        } else if let last = existing.evidence.indices.max(by: {
                            Self.betterEvidence(existing.evidence[$0], existing.evidence[$1])
                        }), Self.betterEvidence(hit.evidence, existing.evidence[last]) {
                            existing.evidence[last] = hit.evidence
                            truncated = true
                        } else {
                            truncated = true
                        }
                    }
                    if !existing.equivalents.contains(hit.row.source) {
                        if existing.equivalents.count < Limits.rowsPerKey {
                            existing.equivalents.append(hit.row.source)
                        } else {
                            truncated = true
                        }
                    }
                    if Self.betterWithinRange(hit, than: existing.hit,
                                              reading: readingMatch, otherReading: existing.readingMatch) {
                        existing.hit = hit
                    }
                    groups[key] = existing
                } else {
                    groups[key] = Group(hit: hit, sense: sense, readingMatch: readingMatch,
                                        evidence: [hit.evidence], equivalents: [hit.row.source])
                }
            }
        }
        return Array(groups.values)
    }

    private func order(_ groups: [Group]) -> [Group] {
        var top: [TextSpan: Group] = [:]
        for group in groups {
            if let prior = top[group.hit.span],
               !Self.betterWithinRange(group.hit, than: prior.hit,
                                       reading: group.readingMatch, otherReading: prior.readingMatch) { continue }
            top[group.hit.span] = group
        }
        var ranks: [TextSpan: RangeOrder] = [:]
        for (span, group) in top {
            ranks[span] = RangeOrder(readingMatch: group.readingMatch, size: span.length, start: span.start)
        }
        return groups.sorted { left, right in
            if left.hit.span != right.hit.span,
               let lhs = ranks[left.hit.span], let rhs = ranks[right.hit.span] {
                if lhs.readingMatch != rhs.readingMatch { return lhs.readingMatch }
                if lhs.size != rhs.size { return lhs.size > rhs.size }
                return lhs.start < rhs.start
            }
            if Self.betterWithinRange(left.hit, than: right.hit,
                                      reading: left.readingMatch, otherReading: right.readingMatch) { return true }
            if Self.betterWithinRange(right.hit, than: left.hit,
                                      reading: right.readingMatch, otherReading: left.readingMatch) { return false }
            if left.sense.gloss != right.sense.gloss { return left.sense.gloss < right.sense.gloss }
            if left.sense.tags != right.sense.tags {
                return left.sense.tags.lexicographicallyPrecedes(right.sense.tags)
            }
            return left.sense.attachmentIDs.lexicographicallyPrecedes(right.sense.attachmentIDs)
        }
    }

    private static func betterWithinRange(_ lhs: Hit, than rhs: Hit, reading: Bool,
                                          otherReading: Bool) -> Bool {
        if lhs.evidence.kind != rhs.evidence.kind { return lhs.evidence.kind < rhs.evidence.kind }
        if reading != otherReading { return reading }
        if lhs.row.priority != rhs.row.priority { return lhs.row.priority < rhs.row.priority }
        if lhs.languageOrder != rhs.languageOrder { return lhs.languageOrder < rhs.languageOrder }
        if lhs.evidence.kind == .morphology, lhs.partCompatibility != rhs.partCompatibility {
            return lhs.partCompatibility == .compatible
        }
        if lhs.row.source.dictionaryID != rhs.row.source.dictionaryID {
            return lhs.row.source.dictionaryID < rhs.row.source.dictionaryID
        }
        if lhs.row.source.entryID != rhs.row.source.entryID { return lhs.row.source.entryID < rhs.row.source.entryID }
        return betterEvidence(lhs.evidence, rhs.evidence)
    }

    private static func betterEvidence(_ lhs: MatchEvidence, _ rhs: MatchEvidence) -> Bool {
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        if lhs.steps.count != rhs.steps.count { return lhs.steps.count < rhs.steps.count }
        if lhs.steps != rhs.steps { return lhs.steps.lexicographicallyPrecedes(rhs.steps) }
        let leftPart = lhs.expectedPartOfSpeech?.rawValue ?? ""
        let rightPart = rhs.expectedPartOfSpeech?.rawValue ?? ""
        if leftPart != rightPart { return leftPart < rightPart }
        let count = min(lhs.referenceSources.count, rhs.referenceSources.count)
        for index in 0..<count {
            let left = lhs.referenceSources[index]
            let right = rhs.referenceSources[index]
            if left.dictionaryID != right.dictionaryID { return left.dictionaryID < right.dictionaryID }
            if left.entryID != right.entryID { return left.entryID < right.entryID }
        }
        return lhs.referenceSources.count < rhs.referenceSources.count
    }

    private func metadataKey(_ hit: Hit) -> IndexKey {
        IndexKey(language: hit.language, term: rules.key(hit.row.entry.headword, language: hit.language),
                 lane: .metadata)
    }

    private func metadataBatch(_ groups: [Group]) -> IndexBatch {
        var seen: Set<IndexKey> = []
        let keys = groups.map { metadataKey($0.hit) }.filter { seen.insert($0).inserted }
        return index.lookup(keys, rowLimit: Limits.rowsPerKey)
    }
}
