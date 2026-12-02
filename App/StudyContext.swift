import Foundation

/// Plain text a learner can keep with a card, independent of the reader and its document identifiers.
struct StudyContext: Equatable, Sendable {
    let excerpt: String
    let sourceLabel: String?

    private static let maximumLength = 160
    private static let sentenceBreak = try! NSRegularExpression(
        pattern: #"(?:[.!?…]+(?=[\p{Pe}\p{Pf}"']*(?:\s|$))|[。！？｡؟۔।॥]+)[\p{Pe}\p{Pf}"']*|[\r\n\u2028\u2029]+"#
    )

    init?(storedExcerpt: String, sourceLabel: String?) {
        let excerpt = Self.plainText(storedExcerpt)
        guard !excerpt.isEmpty, excerpt.utf16.count <= Self.maximumLength else { return nil }
        let label = sourceLabel.map(Self.plainText)
        self.excerpt = excerpt
        self.sourceLabel = label.flatMap { !$0.isEmpty && $0.utf16.count <= 80 ? $0 : nil }
    }

    init?(importedSentence: String) {
        guard !importedSentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        excerpt = importedSentence
        sourceLabel = nil
    }

    /// The offset refers to the actual tapped occurrence, including any inflection.
    static func atTap(in text: String, offset: Int, sourceLabel: String? = nil,
                      leadingCut: Bool = false, trailingCut: Bool = false) -> Self? {
        let original = text as NSString
        guard offset >= 0, offset < original.length else { return nil }
        let hit = original.rangeOfComposedCharacterSequence(at: offset).location
        let from = original.rangeOfComposedCharacterSequence(at: max(0, hit - 180)).location
        let to = NSMaxRange(original.rangeOfComposedCharacterSequence(at: min(original.length - 1, hit + 180)))
        guard to - from <= 512 else { return nil }
        let window = original.substring(with: NSRange(location: from, length: to - from))
        let tap = hit - from
        let breaks = sentenceBreak.matches(in: window, range: NSRange(location: 0, length: to - from))
        let sentenceStart = breaks.last { NSMaxRange($0.range) <= tap }.map { NSMaxRange($0.range) } ?? 0
        let sentenceEnd = breaks.first { $0.range.location > tap }.map { NSMaxRange($0.range) } ?? (to - from)
        let sentence = (window as NSString).substring(with: NSRange(location: sentenceStart,
                                                                    length: sentenceEnd - sentenceStart))
        let length = sentenceEnd - sentenceStart
        var words = MediaLexicon.words(in: sentence).map { NSRange($0.range, in: sentence) }[...]
        var omitStart = sentenceStart == 0 && (from > 0 || leadingCut)
        var omitEnd = sentenceEnd == to - from && (to < original.length || trailingCut)
        if omitStart, words.first?.location == 0 { words = words.dropFirst() }
        if omitEnd, words.last.map(NSMaxRange) == length { words = words.dropLast() }
        guard words.count > 1, let first = words.first, let last = words.last,
              let token = words.first(where: { NSLocationInRange(tap - sentenceStart, $0) }),
              token.length < maximumLength - 2 else { return nil }

        var start = omitStart ? first.location : 0
        var end = omitEnd ? NSMaxRange(last) : length
        if end - start + (omitStart ? 1 : 0) + (omitEnd ? 1 : 0) > maximumLength {
            let budget = maximumLength - 2
            let targetStart = max(start, min(token.location - (budget - token.length) / 2, end - budget))
            let targetEnd = max(targetStart + budget, NSMaxRange(token))
            if targetStart > start, let word = words.first(where: { $0.location >= targetStart }) {
                omitStart = true
                start = word.location
            }
            if targetEnd < end, let word = words.last(where: { NSMaxRange($0) <= targetEnd }) {
                omitEnd = true
                end = NSMaxRange(word)
            }
        }
        guard words.contains(where: { $0 != token && $0.location >= start && NSMaxRange($0) <= end }) else { return nil }
        let excerpt = plainText((sentence as NSString).substring(with: NSRange(location: start, length: end - start)))
        return Self(storedExcerpt: (omitStart ? "…" : "") + excerpt + (omitEnd ? "…" : ""), sourceLabel: sourceLabel)
    }

    private static func plainText(_ text: String) -> String {
        let cleaned = text.unicodeScalars.filter {
            ($0.value >= 32 && !(127...159).contains($0.value)) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
        return String(String.UnicodeScalarView(cleaned)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
