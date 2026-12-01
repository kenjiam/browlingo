import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct PDFRecognizedLine: Identifiable, Sendable {
    struct Word: Sendable {
        let request: LookupRequest
        let bounds: CGRect
    }

    let id: Int
    let text: String
    let words: [Word]
}

private final class PDFRecognition: @unchecked Sendable {
    private let lock = NSLock()
    private var request: VNRecognizeTextRequest?
    private var cancelled = false

    func cancel() {
        let request = lock.withLock {
            cancelled = true
            return self.request
        }
        request?.cancel()
    }

    func recognize(_ file: ReaderFile, page index: Int) throws -> [PDFRecognizedLine] {
        try checkCancellation()
        guard let document = CGPDFDocument(file.url as CFURL), let page = document.page(at: index + 1) else {
            throw MediaReaderError.unreadablePDF
        }
        let crop = page.getBoxRect(.cropBox)
        let rotation = abs(page.rotationAngle) % 180
        let width = rotation == 90 ? crop.height : crop.width
        let height = rotation == 90 ? crop.width : crop.height
        guard width.isFinite, height.isFinite, width > 0, height > 0, max(width, height) <= 20_000 else {
            throw MediaReaderError.fileTooLarge
        }
        let scale = min(3, 2_400 / max(width, height))
        let pixels = CGRect(x: 0, y: 0, width: max(1, floor(width * scale)), height: max(1, floor(height * scale)))
        let transform = page.getDrawingTransform(.cropBox, rect: pixels, rotate: 0, preserveAspectRatio: true)
        guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw MediaReaderError.unreadablePDF }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(pixels)
        context.concatenate(transform)
        context.drawPDFPage(page)
        try checkCancellation()
        guard let image = context.makeImage() else { throw MediaReaderError.unreadablePDF }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        let supported = try request.supportedRecognitionLanguages()
        let desired = ["en-US", "ja-JP", "zh-Hans", "zh-Hant", "ko-KR", "fr-FR", "es-ES", "de-DE"]
            .filter { supported.contains($0) }
        if !desired.isEmpty { request.recognitionLanguages = desired }
        try lock.withLock {
            if cancelled { throw CancellationError() }
            self.request = request
        }
        defer { lock.withLock { self.request = nil } }
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        } catch {
            try checkCancellation()
            throw error
        }
        try checkCancellation()
        let inverse = transform.inverted()
        var lines: [PDFRecognizedLine] = []
        var count = 0
        for observation in (request.results ?? []).prefix(180) {
            try checkCancellation()
            guard let candidate = observation.topCandidates(1).first,
                  candidate.string.utf16.count <= 2_048, count < 600 else { continue }
            let words = MediaLexicon.words(in: candidate.string, limit: min(100, 600 - count))
            let recognized = words.enumerated().compactMap { index, word -> PDFRecognizedLine.Word? in
                guard let rect = try? candidate.boundingBox(for: word.range)?.boundingBox else { return nil }
                let bounds = CGRect(x: rect.minX * pixels.width, y: rect.minY * pixels.height,
                                    width: rect.width * pixels.width, height: rect.height * pixels.height)
                    .applying(inverse).intersection(crop)
                guard !bounds.isNull, !bounds.isEmpty else { return nil }
                let request = MediaLexicon.lookupRequest(in: candidate.string, words: words, at: index)
                return .init(request: request, bounds: bounds)
            }
            count += words.count
            if !words.isEmpty {
                lines.append(.init(id: lines.count, text: candidate.string, words: recognized))
            }
        }
        if lines.isEmpty { throw MediaReaderError.noText }
        return lines
    }

    private func checkCancellation() throws {
        if lock.withLock({ cancelled }) || Task.isCancelled { throw CancellationError() }
    }
}

@MainActor
struct LocalPDFReader: View {
    let library: LibraryModel
    let isActive: Bool
    let testFixtures: Bool
    @State private var file: ReaderFile?
    @State private var document: PDFDocument?
    @State private var pageIndex = 0
    @State private var pageWords = ""
    @State private var lines: [PDFRecognizedLine] = []
    @State private var selected = ""
    @State private var vocabulary: MediaVocabularySnapshot?

    private var statuses: [String: WordStudyStatus] {
        guard let vocabulary, vocabulary.profileID == library.activeProfile?.id else { return [:] }
        return vocabulary.statuses
    }
    @State private var importing = false
    @State private var readingText = false
    @State private var recognition: Task<Void, Never>?
    @State private var recognitionID = UUID()
    @State private var error: String?

    private var extractedText: Bool { !pageWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if let document {
                HStack {
                    Button("Previous page", systemImage: "chevron.left") { showPage(pageIndex - 1, in: document) }
                        .labelStyle(.iconOnly)
                        .disabled(pageIndex == 0)
                    Spacer()
                    Text("Page \(pageIndex + 1) of \(document.pageCount)")
                        .accessibilityIdentifier("pdf.page")
                    Spacer()
                    Button("Next page", systemImage: "chevron.right") { showPage(pageIndex + 1, in: document) }
                        .labelStyle(.iconOnly)
                        .disabled(pageIndex + 1 >= document.pageCount)
                }
                .padding(.horizontal)
                .padding(.vertical, 5)

                PDFReaderSurface(document: document, pageIndex: pageIndex, extracted: pageWords,
                                 lines: lines, selected: selected, statuses: statuses, lookup: lookup)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("PDF page")
                    .accessibilityIdentifier("pdf.canvas")

                if !extractedText && lines.isEmpty {
                    if recognition != nil {
                        HStack {
                            ProgressView("Recognizing text on this page")
                            Spacer()
                            Button("Cancel", action: cancelRecognition)
                        }
                        .padding()
                    } else {
                        Button("Recognize this page", systemImage: "text.viewfinder", action: recognizePage)
                            .accessibilityIdentifier("pdf.recognize")
                            .padding()
                    }
                } else {
                    HStack {
                        Text(extractedText ? "PDF text" : "Recognized on this device")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("pdf.text-source")
                        Spacer()
                        Button("Page text") { readingText = true }
                            .accessibilityIdentifier("pdf.page-text")
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            } else {
                ContentUnavailableView {
                    Label("Open a PDF", systemImage: "doc.richtext")
                } description: {
                    Text("Tap a word on a text page or recognize an image page on this device.")
                } actions: {
                    Button("Choose PDF") { importing = true }
                    #if DEBUG
                    if testFixtures {
                        Button("Open test PDF", action: loadFixture)
                            .accessibilityIdentifier("pdf.test-open")
                    }
                    #endif
                }
            }
        }
        .modifier(MediaLookupOverlay(library: library, isActive: isActive))
        .navigationTitle(file?.url.deletingPathExtension().lastPathComponent ?? "PDF Reader")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Choose PDF", systemImage: "folder") { importing = true }
            }
        }
        .task(id: library.vocabularyRevision) {
            if let next = await MediaVocabularySnapshot.load(from: library), !Task.isCancelled {
                vocabulary = next
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf]) { result in
            do { try open(result.get()) } catch { self.error = error.localizedDescription }
        }
        .alert("PDF Reader", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .onChange(of: library.popup == nil) { _, closed in
            if closed { selected = "" }
        }
        .onDisappear { cancelRecognition() }
        .sheet(isPresented: $readingText) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if extractedText {
                            let paragraphs = Array(pageWords.split(separator: "\n").prefix(150))
                            ForEach(paragraphs.indices, id: \.self) { index in
                                readerLine(String(paragraphs[index]))
                            }
                        } else {
                            ForEach(lines) { readerLine($0.text) }
                        }
                    }
                    .padding()
                }
                .navigationTitle("Page text")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { readingText = false }
                    }
                }
            }
        }
    }

    private func readerLine(_ text: String) -> some View {
        MediaWords(text: text, statuses: statuses) { request in
            readingText = false
            lookup(request)
        }
    }

    private func lookup(_ request: LookupRequest) {
        guard let term = request.candidates.last else { return }
        selected = term
        library.lookup(request)
    }

    private func open(_ url: URL) throws {
        let file = try ReaderFile(url)
        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let bytes = size.fileSize else { throw MediaReaderError.invalidFile }
        guard bytes <= 96 * 1_024 * 1_024 else { throw MediaReaderError.fileTooLarge }
        guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else {
            throw MediaReaderError.unreadablePDF
        }
        guard pdf.pageCount <= 2_000 else { throw MediaReaderError.fileTooLarge }
        self.file = file
        document = pdf
        showPage(0, in: pdf)
    }

    private func showPage(_ index: Int, in pdf: PDFDocument) {
        guard let page = pdf.page(at: index) else { return }
        cancelRecognition()
        library.lookup(nil)
        pageIndex = index
        selected = ""
        lines = []
        let text = page.string ?? ""
        pageWords = String(decoding: text.utf16.prefix(12_000), as: UTF16.self)
    }

    private func cancelRecognition() {
        recognitionID = UUID()
        recognition?.cancel()
        recognition = nil
    }

    private func recognizePage() {
        guard recognition == nil, !extractedText, let file else { return }
        let page = pageIndex
        let id = UUID()
        let engine = PDFRecognition()
        recognitionID = id
        recognition = Task {
            defer { if recognitionID == id { recognition = nil } }
            do {
                let recognized = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        try engine.recognize(file, page: page)
                    }.value
                } onCancel: { engine.cancel() }
                guard !Task.isCancelled, recognitionID == id else { return }
                lines = recognized
            } catch {
                guard !Task.isCancelled, recognitionID == id else { return }
                self.error = error.localizedDescription
            }
        }
    }

    #if DEBUG
    private func loadFixture() {
        guard let url = Bundle.main.url(forResource: "TestReader", withExtension: "pdf") else { return }
        do { try open(url) } catch { self.error = error.localizedDescription }
    }
    #endif
}

@MainActor
private struct PDFReaderSurface: UIViewRepresentable {
    let document: PDFDocument
    let pageIndex: Int
    let extracted: String
    let lines: [PDFRecognizedLine]
    let selected: String
    let statuses: [String: WordStudyStatus]
    let lookup: (LookupRequest) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.autoScales = true
        view.pageOverlayViewProvider = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.update(self, view: view)
    }

    @MainActor
    final class Coordinator: NSObject, PDFPageOverlayViewProvider, UIGestureRecognizerDelegate {
        private var source: PDFReaderSurface
        private let overlays = NSMapTable<PDFPage, PDFMarksView>.weakToWeakObjects()

        init(_ source: PDFReaderSurface) { self.source = source }

        func update(_ source: PDFReaderSurface, view: PDFView) {
            let documentChanged = view.document !== source.document
            let changed = documentChanged || self.source.pageIndex != source.pageIndex ||
                self.source.statuses != source.statuses || self.source.selected != source.selected
            self.source = source
            if documentChanged { view.document = source.document }
            if let page = source.document.page(at: source.pageIndex) {
                if view.currentPage !== page { view.go(to: page) }
                if changed {
                    view.highlightedSelections = vocabularySelections(on: page)
                }
                overlays.object(forKey: page)?.setNeedsDisplay()
            }
        }

        private func vocabularySelections(on page: PDFPage) -> [PDFSelection] {
            guard !source.extracted.isEmpty else { return [] }
            return MediaLexicon.words(in: source.extracted).compactMap { word in
                let status = source.statuses[MediaLexicon.key(word.term)]
                guard status != nil || word.term == source.selected else { return nil }
                let range = NSRange(word.range, in: source.extracted)
                guard range.length > 0, NSMaxRange(range) <= page.numberOfCharacters,
                      let selection = page.selection(for: range),
                      selection.string == word.term else { return nil }
                selection.color = word.term == source.selected
                    ? UIColor.systemBlue.withAlphaComponent(0.3) : UIColor(status?.color ?? .orange).withAlphaComponent(0.28)
                return selection
            }
        }

        @objc func tap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended, let view = sender.view as? PDFView,
                  let page = view.page(for: sender.location(in: view), nearest: false),
                  page === source.document.page(at: source.pageIndex) else { return }
            let point = view.convert(sender.location(in: view), to: page)
            if !source.extracted.isEmpty {
                guard let selection = page.selectionForWord(at: point), let text = selection.string else { return }
                let words = MediaLexicon.words(in: text, limit: 20)
                guard !words.isEmpty else { return }
                let offset = page.characterIndex(at: point)
                let japanese = MediaLexicon.japaneseContext(in: source.extracted, utf16Offset: offset)
                source.lookup(MediaLexicon.lookupRequest(in: text, words: words, at: 0, japanese: japanese))
            } else if let word = source.lines.lazy.flatMap(\.words).first(where: { $0.bounds.contains(point) }) {
                source.lookup(word.request)
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

        func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
            let overlay = PDFMarksView(frame: .zero)
            overlay.backgroundColor = .clear
            overlay.isOpaque = false
            overlay.isUserInteractionEnabled = false
            overlay.contentMode = .redraw
            overlay.drawMarks = { [weak self, weak view, weak page, weak overlay] context in
                guard let self, let view, let page, let overlay else { return }
                let source = self.source
                guard page === source.document.page(at: source.pageIndex) else { return }
                for line in source.lines {
                    for word in line.words {
                        let term = word.request.candidates.last ?? ""
                        let status = source.statuses[MediaLexicon.key(term)]
                        let box = overlay.convert(view.convert(word.bounds, from: page), from: view)
                        let color: UIColor = term == source.selected ? .systemBlue
                            : status.map { UIColor($0.color) } ?? .systemGray
                        if status != nil || term == source.selected {
                            context.setFillColor(color.withAlphaComponent(0.25).cgColor)
                            context.fill(box)
                        }
                        context.setStrokeColor(color.withAlphaComponent(0.65).cgColor)
                        context.setLineWidth(0.8)
                        context.setLineDash(phase: 0, lengths: status?.dash ?? [])
                        context.stroke(box)
                    }
                }
            }
            overlays.setObject(overlay, forKey: page)
            return overlay
        }
    }
}

@MainActor
private final class PDFMarksView: UIView {
    var drawMarks: ((CGContext) -> Void)?

    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { drawMarks?(context) }
    }
}
