import Foundation

struct TextProjection {
    private struct Run {
        let projected: TextSpan
        let original: TextSpan
    }

    let characters: [Character]
    private let offsets: [Int]
    private let runs: [Run]
    private let units: [UInt16]

    init(_ source: SourceText) throws {
        guard source.original.utf8.prefix(Limits.sourceBytes + 1).count <= Limits.sourceBytes else {
            throw LookupError.sourceTooLarge
        }

        let units = Array(source.original.utf16)
        let originalRuns = source.visibleRuns ?? [TextSpan(0, units.count)]
        guard originalRuns.count <= Limits.maxRuns else { throw LookupError.invalidProjection }
        var runs: [Run] = []
        var visibleUnits: [UInt16] = []
        var previousEnd = 0
        for span in originalRuns {
            guard span.start >= previousEnd, span.end >= span.start, span.end <= units.count,
                  Self.isScalarBoundary(span.start, in: units),
                  Self.isScalarBoundary(span.end, in: units) else {
                throw LookupError.invalidProjection
            }
            previousEnd = span.end
            guard span.length > 0 else { continue }
            let projected = TextSpan(visibleUnits.count, visibleUnits.count + span.length)
            visibleUnits.append(contentsOf: units[span.start..<span.end])
            runs.append(Run(projected: projected, original: span))
        }

        let visible = String(decoding: visibleUnits, as: UTF16.self)
        var characters: [Character] = []
        var offsets = [0]
        for character in visible {
            guard characters.count < Limits.sourceGraphemes else { throw LookupError.sourceTooLarge }
            characters.append(character)
            offsets.append(offsets[offsets.count - 1] + String(character).utf16.count)
        }
        self.characters = characters
        self.offsets = offsets
        self.runs = runs
        self.units = units
    }

    private static func isScalarBoundary(_ offset: Int, in units: [UInt16]) -> Bool {
        guard offset >= 0, offset <= units.count else { return false }
        return offset == units.count || !(0xDC00...0xDFFF).contains(units[offset])
    }

    func string(_ span: TextSpan) -> String {
        String(characters[span.start..<span.end])
    }

    func locate(_ span: TextSpan) -> LocatedText? {
        guard span.start >= 0, span.end <= characters.count, span.start < span.end else { return nil }
        let visible = TextSpan(offsets[span.start], offsets[span.end])
        var segments: [TextSpan] = []
        for run in runs {
            let first = max(visible.start, run.projected.start)
            let last = min(visible.end, run.projected.end)
            guard first < last else { continue }
            let start = run.original.start + first - run.projected.start
            let end = run.original.start + last - run.projected.start
            if let previous = segments.last, previous.end == start {
                segments[segments.count - 1] = TextSpan(previous.start, end)
            } else {
                segments.append(TextSpan(start, end))
            }
        }
        guard let first = segments.first, let last = segments.last else { return nil }
        return LocatedText(visible: string(span), original: TextSpan(first.start, last.end),
                           segments: segments)
    }

    func tap(_ original: Int) throws -> Int {
        guard Self.isScalarBoundary(original, in: units),
              let run = runs.first(where: { $0.original.contains(original) }) else {
            throw LookupError.invalidAnchor
        }
        let position = original - run.original.start + run.projected.start
        guard let character = offsets.lastIndex(where: { $0 <= position }),
              character < characters.count else { throw LookupError.invalidAnchor }
        return character
    }

    func selection(_ original: TextSpan) throws -> TextSpan {
        guard original.start < original.end,
              Self.isScalarBoundary(original.start, in: units),
              Self.isScalarBoundary(original.end, in: units),
              let first = runs.first(where: { $0.original.contains(original.start) }),
              let last = runs.last(where: {
                  $0.original.start < original.end && original.end <= $0.original.end
              }),
              let start = offsets.firstIndex(of: original.start - first.original.start + first.projected.start),
              let end = offsets.firstIndex(of: original.end - last.original.start + last.projected.start),
              start < end else { throw LookupError.invalidAnchor }
        return TextSpan(start, end)
    }

    func trimmed(_ span: TextSpan) -> TextSpan? {
        let range = span.start..<span.end
        guard let first = range.first(where: { !characters[$0].isWhitespace }),
              let last = range.last(where: { !characters[$0].isWhitespace }) else { return nil }
        return TextSpan(first, last + 1)
    }

    func sentence(around span: TextSpan) -> LocatedText? {
        let terminals: Set<Character> = [".", "?", "!", "。", "！", "？", "…", "\n", "\r\n"]
        var first = span.start
        while first > 0 && !terminals.contains(characters[first - 1]) { first -= 1 }
        var last = span.end
        while last < characters.count && !terminals.contains(characters[last]) { last += 1 }
        if last < characters.count && !characters[last].isWhitespace { last += 1 }
        return trimmed(TextSpan(first, last)).flatMap { locate($0) }
    }
}

struct SpanBatch {
    struct VoiceWindow {
        let start: Int
        let endings: Set<Int>

        func contains(_ span: TextSpan) -> Bool { span.start >= start && endings.contains(span.end) }
    }

    let spans: [TextSpan]
    let truncated: Bool
    let voiceSpans: [TextSpan]
    let voiceWindow: VoiceWindow?

    init(spans: [TextSpan], truncated: Bool, voiceSpans: [TextSpan] = [], voiceWindow: VoiceWindow? = nil) {
        self.spans = spans
        self.truncated = truncated
        self.voiceSpans = voiceSpans
        self.voiceWindow = voiceWindow
    }
}

enum WordSpans {
    private static let joiners: Set<Character> = ["'", "’", "ʼ", "-", "‐", "‑"]
    private static let quotes: Set<Character> = ["'", "’", "‘", "\"", "“", "”", "«", "»"]
    private static let maxPhraseTokens = 8

    static func lexical(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    static func isVoiceLetter(_ character: Character) -> Bool {
        character.isLetter && !joiners.contains(character)
            && character.unicodeScalars.first?.properties.generalCategory != .letterNumber
    }

    static func isWordToken(_ value: String) -> Bool {
        let characters = Array(value)
        guard !characters.isEmpty else { return false }
        return characters.indices.allSatisfy { index in
            if lexical(characters[index]) { return true }
            return joiners.contains(characters[index]) && index > 0 && index + 1 < characters.count
                && lexical(characters[index - 1]) && lexical(characters[index + 1])
        }
    }

    static func explicit(_ span: TextSpan, in projection: TextProjection) -> SpanBatch {
        guard var span = projection.trimmed(span) else {
            return SpanBatch(spans: [], truncated: false)
        }
        let characters = projection.characters
        if span.length > 2, quotes.contains(characters[span.start]),
           quotes.contains(characters[span.end - 1]) {
            span = TextSpan(span.start + 1, span.end - 1)
        }
        guard span.length <= Limits.spanGraphemes else {
            return SpanBatch(spans: [], truncated: true)
        }
        return SpanBatch(spans: [span], truncated: false)
    }

    static func around(_ tap: Int, in characters: [Character], unspaced: Bool,
                       voiceEnding: ((ArraySlice<Character>) -> Bool)? = nil) -> SpanBatch {
        if unspaced { return unspacedSpans(tap, in: characters, voiceEnding: voiceEnding) }
        func isToken(_ index: Int) -> Bool {
            if lexical(characters[index]) { return true }
            return joiners.contains(characters[index]) && index > 0 && index + 1 < characters.count
                && lexical(characters[index - 1]) && lexical(characters[index + 1])
        }
        guard isToken(tap) else { return SpanBatch(spans: [], truncated: false) }
        func token(_ index: Int) -> TextSpan {
            var start = index
            var end = index + 1
            while start > 0 && isToken(start - 1) { start -= 1 }
            while end < characters.count && isToken(end) { end += 1 }
            return TextSpan(start, end)
        }

        let center = token(tap)
        guard center.length <= Limits.spanGraphemes else {
            return SpanBatch(spans: [], truncated: true)
        }

        var starts = [center.start]
        var ends = [center.end]
        var cursor = center.start
        while starts.count < maxPhraseTokens && cursor > 0 && characters[cursor - 1].isWhitespace {
            while cursor > 0 && phraseSpace(characters[cursor - 1]) { cursor -= 1 }
            guard cursor > 0, isToken(cursor - 1) else { break }
            cursor = token(cursor - 1).start
            starts.append(cursor)
        }
        cursor = center.end
        while ends.count < maxPhraseTokens && cursor < characters.count && characters[cursor].isWhitespace {
            while cursor < characters.count && phraseSpace(characters[cursor]) { cursor += 1 }
            guard cursor < characters.count, isToken(cursor) else { break }
            cursor = token(cursor).end
            ends.append(cursor)
        }

        var spans: [TextSpan] = []
        for (before, start) in starts.enumerated() {
            for (after, end) in ends.enumerated() where before + after < maxPhraseTokens {
                let span = TextSpan(start, end)
                if span.length <= Limits.spanGraphemes { spans.append(span) }
            }
        }
        return bounded(spans, anchorStart: center.start)
    }

    private static func phraseSpace(_ character: Character) -> Bool {
        character.isWhitespace && !character.isNewline
    }

    private static func unspacedSpans(_ tap: Int, in characters: [Character],
                                      voiceEnding: ((ArraySlice<Character>) -> Bool)?) -> SpanBatch {
        func eligible(_ index: Int) -> Bool {
            lexical(characters[index]) || characters[index] == "ー" || characters[index] == "ｰ"
        }
        guard eligible(tap) else { return SpanBatch(spans: [], truncated: false) }
        var start = tap
        var end = tap + 1
        while start > 0 && tap - start + 1 < Limits.spanGraphemes && eligible(start - 1) {
            start -= 1
        }
        while end < characters.count && end - tap < Limits.spanGraphemes && eligible(end) {
            end += 1
        }
        var spans: [TextSpan] = []
        for left in start...tap {
            let lastEnd = min(end, left + Limits.spanGraphemes)
            for right in (tap + 1)...lastEnd { spans.append(TextSpan(left, right)) }
        }

        // Preserve every span starting at the tap and short words tapped in the middle.
        let primary = spans.filter { $0.start == tap }.sorted { $0.length > $1.length }
        let surrounding = spans.filter { $0.start != tap }
        let nearby = bounded(surrounding.filter { $0.length <= 6 }, anchorStart: tap)
        let others = bounded(surrounding.filter { $0.length > 6 }, anchorStart: tap)
        let count = Limits.maxSpans - primary.count - nearby.spans.count
        let selected = primary + nearby.spans + Array(others.spans.prefix(count))
        let truncated = others.truncated || others.spans.count > count
        guard let voiceEnding, isVoiceLetter(characters[tap]) else {
            return SpanBatch(spans: selected, truncated: truncated)
        }
        // Ordinary unspaced lookup includes digits. Voice endings stay inside the
        // contiguous letter run containing the tap.
        let voiceStart = (start..<tap).last { !isVoiceLetter(characters[$0]) }.map { $0 + 1 } ?? start
        let voiceEnd = ((tap + 1)..<end).first { !isVoiceLetter(characters[$0]) } ?? end
        let ends = Set(((tap + 1)...voiceEnd).filter { voiceEnding(characters[voiceStart..<$0]) })
        guard !ends.isEmpty else { return SpanBatch(spans: selected, truncated: truncated) }
        let voiceWindow = SpanBatch.VoiceWindow(start: voiceStart, endings: ends)
        guard truncated else {
            return SpanBatch(spans: selected, truncated: false, voiceWindow: voiceWindow)
        }
        // Long runs can crowd out an inflection tapped in the middle.
        let existing = Set(selected)
        let extra = surrounding.filter { voiceWindow.contains($0) && !existing.contains($0) }
            .sorted {
                if $0.length != $1.length { return $0.length < $1.length }
                return $0.start < $1.start
            }
        return SpanBatch(spans: selected, truncated: true, voiceSpans: Array(extra.prefix(Limits.spanGraphemes)),
                         voiceWindow: voiceWindow)
    }

    private static func bounded(_ spans: [TextSpan], anchorStart: Int) -> SpanBatch {
        let sorted = spans.sorted {
            if $0.length != $1.length { return $0.length > $1.length }
            return abs($0.start - anchorStart) < abs($1.start - anchorStart)
        }
        return SpanBatch(spans: Array(sorted.prefix(Limits.maxSpans)),
                         truncated: sorted.count > Limits.maxSpans)
    }
}
