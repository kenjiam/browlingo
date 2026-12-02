import SwiftUI

@MainActor
struct MediaReadersView: View {
    let library: LibraryModel
    let isActive: Bool
    let testFixtures: Bool

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    ReaderEntryView(library: library, isActive: isActive, showTestFixtures: testFixtures)
                        .id(library.activeProfile?.id)
                } label: {
                    Label("EPUB & Mokuro", systemImage: "books.vertical")
                }
                .accessibilityIdentifier("readers.publications")
                NavigationLink {
                    LocalPDFReader(library: library, isActive: isActive, testFixtures: testFixtures)
                } label: {
                    Label("PDF Reader", systemImage: "doc.richtext")
                }
                .accessibilityIdentifier("readers.pdf")
                NavigationLink {
                    SubtitleReader(library: library, isActive: isActive, testFixtures: testFixtures)
                } label: {
                    Label("Video & Subtitles", systemImage: "captions.bubble")
                }
                .accessibilityIdentifier("readers.subtitles")
            }
            .navigationTitle("Library")
        }
    }
}

@MainActor
struct MediaLookupOverlay: ViewModifier {
    let library: LibraryModel
    let isActive: Bool

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if isActive, let popup = library.popup {
                DictionaryPopupView(popup: popup, library: library, close: { library.lookup(nil) })
                    .frame(maxHeight: 250)
                    .padding(10)
            }
        }
        .onDisappear { if isActive { library.lookup(nil) } }
    }
}

struct MediaVocabularySnapshot {
    let profileID: String
    let statuses: [String: WordStudyStatus]

    @MainActor
    static func load(from library: LibraryModel) async -> Self? {
        guard let profileID = library.activeProfile?.id else { return nil }
        let storage = library.storage
        let vocabulary = try? await storage.pageVocabulary()
        guard !Task.isCancelled, storage === library.storage,
              profileID == library.activeProfile?.id else { return nil }
        return Self(profileID: profileID, statuses: vocabulary.map(MediaLexicon.statuses) ?? [:])
    }
}

@MainActor
struct MediaWords: View {
    let text: String
    let statuses: [String: WordStudyStatus]
    let lookup: (LookupRequest) -> Void

    var body: some View {
        let limit = 250
        let words = MediaLexicon.words(in: text, limit: limit)
        if words.isEmpty {
            Text(verbatim: text)
        } else {
            FlowWords {
                ForEach(words.indices, id: \.self) { index in
                    let word = words[index]
                    let status = statuses[MediaLexicon.key(word.term)]
                    let start = index == 0 ? text.startIndex : word.range.lowerBound
                    let end = index + 1 < words.count ? words[index + 1].range.lowerBound
                        : (words.count == limit ? word.range.upperBound : text.endIndex)
                    let label = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                    Button {
                        lookup(MediaLexicon.lookupRequest(in: text, words: words, at: index))
                    } label: {
                        Text(verbatim: label).underline(status != nil, color: status?.color)
                            .foregroundStyle(.primary)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(word.term)
                    .accessibilityValue(status?.title ?? "")
                    .accessibilityHint("Look up word")
                }
                if words.count == limit, let end = words.last?.range.upperBound, end < text.endIndex {
                    Text(verbatim: String(text[end...]).trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

private struct FlowWords: Layout {
    private let gap: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .greatestFiniteMagnitude, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, result.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var height: CGFloat = 0
        var maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += height + gap
                height = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            maxX = max(maxX, x + size.width)
            x += size.width + gap
            height = max(height, size.height)
        }
        return (CGSize(width: maxX, height: y + height), frames)
    }
}
