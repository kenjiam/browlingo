import BrowLingoCore
import SwiftUI
import UIKit

@MainActor
struct MediaReadersView: View {
    let library: LibraryModel
    let isActive: Bool
    let testFixtures: Bool

    var body: some View {
        Group {
            if let resumeFile = library.publicationResumeFile {
                let generation = library.readerCatalogOwner.generation
                ReaderLibraryView(library: library, isActive: isActive, testFixtures: testFixtures,
                                  resumeFile: resumeFile, generation: generation)
                    .id(generation)
            } else {
                ProgressView()
            }
        }
    }
}

@MainActor
private struct ReaderLibraryView: View {
    let library: LibraryModel
    let isActive: Bool
    let testFixtures: Bool
    let resumeFile: URL
    let generation: UUID
    @State private var catalog: ReaderLibrary?

    var body: some View {
        NavigationStack {
            List {
                if let catalog {
                    NavigationLink {
                        ReaderEntryView(library: library, catalog: catalog, isActive: isActive, showTestFixtures: testFixtures)
                    } label: {
                        Label("EPUB & Mokuro", systemImage: "books.vertical")
                    }
                    .accessibilityIdentifier("readers.publications")
                    NavigationLink {
                        LocalPDFReader(library: library, catalog: catalog, isActive: isActive, testFixtures: testFixtures)
                    } label: {
                        Label("PDF Reader", systemImage: "doc.richtext")
                    }
                    .accessibilityIdentifier("readers.pdf")
                    NavigationLink {
                        SubtitleReader(library: library, catalog: catalog, isActive: isActive, testFixtures: testFixtures)
                    } label: {
                        Label("Video & Subtitles", systemImage: "captions.bubble")
                    }
                    .accessibilityIdentifier("readers.subtitles")
                    if !catalog.entries.isEmpty {
                        Section("Local files") {
                            ForEach(catalog.entries) { entry in
                                NavigationLink(value: entry.id) {
                                    Label(entry.title, systemImage: icon(for: entry.kind))
                                }
                                .accessibilityIdentifier("library.local.\(entry.kind.rawValue)")
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: UUID.self) { id in
                if let catalog, let entry = catalog.entries.first(where: { $0.id == id }) {
                    switch entry.kind {
                    case .pdf:
                        LocalPDFReader(library: library, catalog: catalog, isActive: isActive,
                                       testFixtures: testFixtures, initialEntry: entry)
                    case .epub, .mokuroFolder, .mokuroFiles:
                        ReaderEntryView(library: library, catalog: catalog, isActive: isActive,
                                        showTestFixtures: testFixtures, initialEntry: entry)
                    case .video, .subtitles:
                        SubtitleReader(library: library, catalog: catalog, isActive: isActive,
                                       testFixtures: testFixtures, initialEntry: entry)
                    }
                }
            }
        }
        .task {
            let owner = library.readerCatalogOwner
            guard catalog == nil, !Task.isCancelled, generation == owner.generation else { return }
            #if DEBUG
            if testFixtures, ProcessInfo.processInfo.environment["BROWLINGO_TEST_LEGACY_EPUB"] == "1",
               !FileManager.default.fileExists(atPath: resumeFile.path),
               let fixture = Bundle.main.url(forResource: "TestReader2", withExtension: "epub"),
               let bookmark = try? PublicationResume.bookmark(for: fixture) {
                try? PublicationResume(kind: .epub, source: bookmark, images: nil, title: "Legacy harbor fixture",
                                       index: 1, path: "OEBPS/chapters/chapter-1.xhtml").save(to: resumeFile)
            }
            #endif
            let loaded = ReaderLibrary(resumeFile: resumeFile)
            owner.register(loaded, generation: generation)
            catalog = loaded
        }
        .alert("Save to Library", isPresented: Binding(
            get: { catalog?.issue != nil }, set: { if !$0 { catalog?.clearIssue() } }
        )) {
            Button("OK", role: .cancel) { catalog?.clearIssue() }
        } message: {
            Text(catalog?.issue ?? "")
        }
    }

    private func icon(for kind: ReaderLibraryEntry.Kind) -> String {
        switch kind {
        case .pdf: "doc.richtext"
        case .epub, .mokuroFolder, .mokuroFiles: "book"
        case .video: "film"
        case .subtitles: "captions.bubble"
        }
    }
}

@MainActor
struct ReaderDirectionSettings: View {
    @AppStorage(ReaderDirection.preferenceKey) private var direction: ReaderDirection = .leftToRight

    var body: some View {
        Section("Reading") {
            Picker("Default reading direction", selection: $direction) {
                ForEach(ReaderDirection.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.reader-direction")
        }
    }
}

private extension ReaderDirection {
    var title: LocalizedStringKey {
        switch self {
        case .leftToRight: "Left to right"
        case .rightToLeft: "Right to left"
        }
    }
}

@MainActor
struct ReaderDirectionMenu: View {
    @Binding var direction: ReaderDirection

    var body: some View {
        Menu("Reading direction", systemImage: "arrow.left.and.right") {
            Picker("Reading direction", selection: $direction) {
                ForEach(ReaderDirection.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        }
        .accessibilityIdentifier("reader.direction")
    }
}

@MainActor
struct MediaLookupOverlay: ViewModifier {
    private enum CoordinateSpace { static let viewport = "mediaLookupViewport" }

    let library: LibraryModel
    let isActive: Bool
    var anchor: LookupAnchor?
    var insets: UIEdgeInsets = .zero
    var close: (() -> Void)?
    var showDetails: (() -> Void)?
    var detailsPresented = false
    var cardFrameChanged: ((CGRect) -> Void)?

    func body(content: Content) -> some View {
        content.overlay {
            if isActive, let popup = library.popup {
                LookupPlacement(anchor: anchor, upperHalf: popup.request.upperHalf, insets: insets) {
                    DictionaryPopupView(popup: popup, library: library, close: close ?? { library.lookup(nil) },
                                        compact: true, detailsPresented: detailsPresented, showDetails: showDetails)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .named(CoordinateSpace.viewport))
                        } action: { frame in
                            cardFrameChanged?(frame)
                        }
                }
            }
        }
        .coordinateSpace(name: CoordinateSpace.viewport)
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
    let kind: DocumentKind
    let documentID: String
    let unitID: String
    let selection: DictionarySelection?
    let lookup: (LookupRequest) -> Void

    private func isSelected(_ range: NSRange) -> Bool {
        guard let selection, selection.input.source.kind == kind,
              selection.input.source.documentID == documentID, selection.input.source.unitID == unitID else {
            return false
        }
        return selection.segments.contains { $0.location <= range.location && NSMaxRange($0) >= NSMaxRange(range) }
    }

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
                    let range = NSRange(word.range, in: text)
                    Button {
                        let input = DictionaryInput.tap(in: text, at: range.location, kind: kind,
                                                        documentID: documentID, unitID: unitID)
                        let context = StudyContext.atTap(in: text, offset: range.location)
                        lookup(MediaLexicon.lookupRequest(in: text, words: words, at: index,
                                                          dictionaryInput: input, studyContext: context))
                    } label: {
                        Text(verbatim: label).underline(status != nil, color: status?.color)
                            .foregroundStyle(.primary)
                            .padding(.vertical, 4)
                            .background(label == word.term && isSelected(range) ? Color.accentColor.opacity(0.22) : .clear)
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
