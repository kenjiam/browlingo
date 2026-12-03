import BrowLingoCore
import CryptoKit
import PDFKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct PDFRecognizedLine: Identifiable, Sendable {
    struct Word: Sendable {
        let request: LookupRequest
        let range: NSRange
        let bounds: CGRect
    }

    let id: Int
    let text: String
    let words: [Word]
}

private enum PDFReaderHit {
    case embedded(PDFSelection)
    case recognized(CGRect)

    func bounds(on page: PDFPage, at point: CGPoint) -> CGRect {
        switch self {
        case .embedded(let selection):
            let lines = selection.selectionsByLine().map { $0.bounds(for: page) }
            return lines.first { $0.insetBy(dx: -1, dy: -1).contains(point) } ?? selection.bounds(for: page)
        case .recognized(let bounds):
            return bounds
        }
    }
}

enum PDFLookupGeometry {
    static func anchor(for rect: CGRect, in viewport: CGRect) -> LookupAnchor? {
        guard !viewport.isEmpty, !viewport.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite else { return nil }
        let visible = rect.intersection(viewport)
        guard !visible.isEmpty else { return nil }
        return LookupAnchor([
            Double((visible.minX - viewport.minX) / viewport.width),
            Double((visible.minY - viewport.minY) / viewport.height),
            Double((visible.maxX - viewport.minX) / viewport.width),
            Double((visible.maxY - viewport.minY) / viewport.height)
        ])
    }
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

    func recognize(_ file: ReaderFile, page index: Int, documentID: String, recognitionID: UUID) throws -> [PDFRecognizedLine] {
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
            let unitID = "\(index):\(recognitionID.uuidString):\(lines.count)"
            let recognized = words.enumerated().compactMap { index, word -> PDFRecognizedLine.Word? in
                guard let rect = try? candidate.boundingBox(for: word.range)?.boundingBox else { return nil }
                let bounds = CGRect(x: rect.minX * pixels.width, y: rect.minY * pixels.height,
                                    width: rect.width * pixels.width, height: rect.height * pixels.height)
                    .applying(inverse).intersection(crop)
                guard !bounds.isNull, !bounds.isEmpty else { return nil }
                let range = NSRange(word.range, in: candidate.string)
                let input = DictionaryInput.tap(in: candidate.string, at: range.location, kind: .pdfOCR,
                                                documentID: documentID, unitID: unitID)
                let request = MediaLexicon.lookupRequest(in: candidate.string, words: words, at: index,
                                                          dictionaryInput: input)
                return .init(request: request, range: range, bounds: bounds)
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
    private enum ReaderSheet: Hashable, Identifiable {
        case pageText, lookupDetails
        var id: Self { self }
    }

    let library: LibraryModel
    let catalog: ReaderLibrary
    let isActive: Bool
    let testFixtures: Bool
    var initialEntry: ReaderLibraryEntry?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var file: ReaderFile?
    @State private var documentDigest: Data?
    @State private var document: PDFDocument?
    @State private var embeddedTextDocument: PDFDocument?
    @State private var dictionaryDocumentID = UUID().uuidString
    @State private var entryID: UUID?
    @State private var direction = ReaderDirection.appDefault
    @State private var pageIndex = 0
    @State private var pageWords = ""
    @State private var recognizedPage: (index: Int, lines: [PDFRecognizedLine])?
    @State private var selected: PDFReaderHit?
    @State private var lookupAnchor: LookupAnchor?
    @State private var lookupCardFrame = CGRect.null
    @State private var vocabulary: MediaVocabularySnapshot?

    private var statuses: [String: WordStudyStatus] {
        guard let vocabulary, vocabulary.profileID == library.activeProfile?.id else { return [:] }
        return vocabulary.statuses
    }
    @State private var importing = false
    @State private var opening = false
    @State private var openingTask: Task<Void, Never>?
    @State private var attemptedReopen = false
    @State private var sheet: ReaderSheet?
    @State private var recognition: Task<Void, Never>?
    @State private var recognitionID = UUID()
    @State private var error: String?

    private var extractedText: Bool { !pageWords.isEmpty }
    private var lines: [PDFRecognizedLine] { recognizedPage?.index == pageIndex ? recognizedPage?.lines ?? [] : [] }

    var body: some View {
        VStack(spacing: 0) {
            if let document {
                let entryID = self.entryID
                let entry = catalog.entries.first { $0.id == entryID }
                HStack {
                    Button("Previous page", systemImage: direction.previousIcon) { showPage(pageIndex - 1, in: document) }
                        .labelStyle(.iconOnly)
                        .disabled(pageIndex == 0)
                    Spacer()
                    Text("Page \(pageIndex + 1) of \(document.pageCount)")
                        .accessibilityIdentifier("pdf.page")
                    Spacer()
                    Button("Next page", systemImage: direction.nextIcon) { showPage(pageIndex + 1, in: document) }
                        .labelStyle(.iconOnly)
                        .disabled(pageIndex + 1 >= document.pageCount)
                }
                .environment(\.layoutDirection, direction.reversed ? .rightToLeft : .leftToRight)
                .padding(.horizontal)
                .padding(.vertical, 5)

                PDFReaderSurface(document: document, dictionaryDocumentID: dictionaryDocumentID,
                                 pageIndex: pageIndex, direction: direction,
                                 digest: documentDigest, savedPosition: entry?.page == pageIndex ? entry?.pdfPosition : nil,
                                 isActive: isActive && scenePhase == .active,
                                 extracted: pageWords, lines: lines, selected: selected, statuses: statuses,
                                 lookupCardFrame: library.popup == nil ? .null : lookupCardFrame,
                                 presentingDetails: sheet == .lookupDetails,
                                 dictionarySelection: isActive ? library.popup?.selection : nil,
                                 lookup: lookup, moveLookupAnchor: { lookupAnchor = $0 },
                                 pageChanged: { index in showPage(index, in: document) },
                                 positionChanged: { index, position in
                    guard let entryID else { return }
                    catalog.update(entryID) {
                        if $0.page == index { $0.pdfPosition = position }
                    }
                },
                                 dismissLookup: { if sheet != .lookupDetails { library.lookup(nil) } },
                                 followExternalLink: { openURL($0) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("PDF page")
                    .accessibilityIdentifier("pdf.canvas")
                    .modifier(MediaLookupOverlay(library: library, isActive: isActive, anchor: lookupAnchor,
                                                 showDetails: { sheet = .lookupDetails },
                                                 detailsPresented: sheet == .lookupDetails,
                                                 cardFrameChanged: { lookupCardFrame = $0 }))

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
                        Button("Page text") { sheet = .pageText }
                            .accessibilityIdentifier("pdf.page-text")
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            } else if opening {
                ProgressView("Opening PDF…").frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .navigationTitle(file?.url.deletingPathExtension().lastPathComponent ?? "PDF Reader")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Choose PDF", systemImage: "folder") { importing = true }.disabled(opening)
            }
            if document != nil {
                ToolbarItem(placement: .primaryAction) {
                    ReaderDirectionMenu(direction: Binding(get: { direction }, set: { next in
                        if direction != next { library.lookup(nil) }
                        direction = next
                        if let entryID { catalog.update(entryID) { $0.direction = next } }
                    }))
                }
            }
        }
        .task {
            guard !attemptedReopen, let initialEntry else { return }
            attemptedReopen = true
            do { open(try PublicationResume.resolve(initialEntry.source, allowStale: true), entry: initialEntry) }
            catch { self.error = MediaReaderError.unavailable.localizedDescription }
        }
        .task(id: library.vocabularyRevision) {
            if let next = await MediaVocabularySnapshot.load(from: library), !Task.isCancelled {
                vocabulary = next
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf]) { result in
            do { open(try result.get()) } catch { self.error = error.localizedDescription }
        }
        .alert("PDF Reader", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .onChange(of: library.popup == nil) { _, closed in
            if closed {
                selected = nil
                lookupAnchor = nil
                lookupCardFrame = .null
            }
        }
        .onDisappear {
            if isActive, sheet != .lookupDetails { library.lookup(nil) }
            cancelRecognition()
            openingTask?.cancel()
        }
        .sheet(item: $sheet) { presented in
            switch presented {
            case .lookupDetails:
                DictionaryLookupDetails(library: library, close: { sheet = nil })
            case .pageText:
                pageTextSheet
            }
        }
    }

    private var pageTextSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if extractedText {
                        let paragraphs = Array(pageWords.split(separator: "\n").prefix(150))
                        ForEach(paragraphs.indices, id: \.self) { index in
                            readerLine(String(paragraphs[index]), kind: .pdfText, unit: index)
                        }
                    } else {
                        ForEach(lines) { readerLine($0.text, kind: .pdfOCR, unit: $0.id) }
                    }
                }
                .padding()
            }
            .navigationTitle("Page text")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { sheet = nil }
                }
            }
        }
    }

    private func readerLine(_ text: String, kind: DocumentKind, unit: Int) -> some View {
        MediaWords(text: text, statuses: statuses, kind: kind, documentID: dictionaryDocumentID,
                   unitID: "transcript:\(pageIndex):\(unit)", selection: nil) { request in
            sheet = nil
            lookup(request, nil)
        }
    }

    private func lookup(_ request: LookupRequest, _ hit: PDFReaderHit?) {
        selected = hit
        lookupAnchor = request.anchor
        library.lookup(request)
    }

    private func open(_ url: URL, entry: ReaderLibraryEntry? = nil) {
        guard !opening else { return }
        opening = true
        openingTask = Task {
            defer { opening = false }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    let file = try ReaderFile(url)
                    let digest = try file.coordinated { url in
                        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                        guard size.isRegularFile == true, let bytes = size.fileSize else { throw MediaReaderError.invalidFile }
                        let limit = 96 * 1_024 * 1_024
                        guard bytes <= limit else { throw MediaReaderError.fileTooLarge }
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        var hash = SHA256()
                        var total = 0
                        while let data = try handle.read(upToCount: 1_024 * 1_024), !data.isEmpty {
                            try Task.checkCancellation()
                            total += data.count
                            guard total <= limit else { throw MediaReaderError.fileTooLarge }
                            hash.update(data: data)
                        }
                        return Data(hash.finalize())
                    }
                    return (file, digest)
                }
                let (file, digest) = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard let pdf = PDFDocument(url: file.url), !pdf.isLocked, pdf.pageCount > 0 else {
                    throw MediaReaderError.unreadablePDF
                }
                guard pdf.pageCount <= 2_000 else { throw MediaReaderError.fileTooLarge }
                // PDFView can add Live Text to a PDFPage after displaying it. Keep the
                // embedded text source outside the view so image pages still offer OCR.
                guard let textPDF = PDFDocument(url: file.url), !textPDF.isLocked,
                      textPDF.pageCount == pdf.pageCount else {
                    throw MediaReaderError.unreadablePDF
                }
                let opened: ReaderLibraryEntry?
                if let entry {
                    catalog.opened(entry)
                    opened = entry
                } else {
                    do {
                        let bookmark = try PublicationResume.bookmark(for: url)
                        opened = catalog.open(.pdf, title: url.deletingPathExtension().lastPathComponent, source: bookmark)
                    } catch {
                        opened = nil
                        self.error = error.localizedDescription
                    }
                }
                self.file = file
                documentDigest = digest
                embeddedTextDocument = textPDF
                document = pdf
                dictionaryDocumentID = UUID().uuidString
                recognizedPage = nil
                entryID = opened?.id
                direction = opened?.direction ?? .appDefault
                showPage(min(opened?.page ?? 0, pdf.pageCount - 1), in: pdf)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = entry == nil ? error.localizedDescription
                    : "\(MediaReaderError.unavailable.localizedDescription) \(error.localizedDescription)"
            }
        }
    }

    private func showPage(_ index: Int, in pdf: PDFDocument) {
        guard document === pdf, pdf.page(at: index) != nil else { return }
        cancelRecognition()
        library.lookup(nil)
        pageIndex = index
        selected = nil
        let text = embeddedTextDocument?.page(at: index)?.string ?? ""
        let boundedText = String(decoding: text.utf16.prefix(12_000), as: UTF16.self)
        pageWords = boundedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : boundedText
        if let entryID, catalog.entries.first(where: { $0.id == entryID })?.page != index {
            catalog.update(entryID) {
                $0.page = index
                $0.pdfPosition = nil
            }
        }
    }

    private func cancelRecognition() {
        recognitionID = UUID()
        recognition?.cancel()
        recognition = nil
    }

    private func recognizePage() {
        guard recognition == nil, !extractedText, let file else { return }
        let page = pageIndex
        let documentID = dictionaryDocumentID
        let id = UUID()
        let engine = PDFRecognition()
        recognitionID = id
        recognition = Task {
            defer { if recognitionID == id { recognition = nil } }
            do {
                let recognized = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        try engine.recognize(file, page: page, documentID: documentID, recognitionID: id)
                    }.value
                } onCancel: { engine.cancel() }
                guard !Task.isCancelled, recognitionID == id else { return }
                recognizedPage = (page, recognized)
            } catch {
                guard !Task.isCancelled, recognitionID == id else { return }
                self.error = error.localizedDescription
            }
        }
    }

    #if DEBUG
    private func loadFixture() {
        guard let url = Bundle.main.url(forResource: "TestReader", withExtension: "pdf") else { return }
        open(url)
    }
    #endif
}

enum PDFTextHit {
    static func at(_ point: CGPoint, on page: PDFPage, text: String, upperHalf: Bool,
                   documentID: String = "pdf", unitID: String = "page") -> (LookupRequest, PDFSelection)? {
        let offset = page.characterIndex(at: point)
        guard offset >= 0, offset < page.numberOfCharacters else { return nil }

        // Tokenize around the glyph PDFKit reported. A native word selection can span
        // an entire unspaced Japanese run, including in a vertical column.
        let original = text as NSString
        if offset < original.length {
            let hit = original.rangeOfComposedCharacterSequence(at: offset)
            let start = original.rangeOfComposedCharacterSequence(at: max(0, hit.location - 96)).location
            let end = NSMaxRange(original.rangeOfComposedCharacterSequence(at: min(original.length - 1, hit.location + 96)))
            let window = original.substring(with: NSRange(location: start, length: end - start))
            let tokens = MediaLexicon.words(in: window)
            if let index = tokens.firstIndex(where: { NSLocationInRange(offset - start, NSRange($0.range, in: window)) }) {
                let token = NSRange(tokens[index].range, in: window)
                let range = NSRange(location: start + token.location, length: token.length)
                if NSMaxRange(range) <= page.numberOfCharacters,
                   let selected = page.selection(for: range), selected.string == tokens[index].term,
                   selected.bounds(for: page).insetBy(dx: -1, dy: -1).contains(point) {
                    let context = MediaLexicon.japaneseContext(in: text, utf16Offset: hit.location)
                    let input = DictionaryInput.tap(in: window, at: hit.location - start, kind: .pdfText,
                                                    documentID: documentID, unitID: unitID, sourceOffset: start)
                    let request = MediaLexicon.lookupRequest(in: window, words: tokens, at: index,
                                                              japanese: context, upperHalf: upperHalf,
                                                              dictionaryInput: input)
                    return (withLineContext(request, page: page, window: window, pageStart: start,
                                            words: tokens, hit: index, offset: offset - start), selected)
                }
            }
        }

        guard let selected = page.selectionForWord(at: point), let word = selected.string,
              selected.bounds(for: page).insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        let tokens = MediaLexicon.words(in: word, limit: 20)
        guard !tokens.isEmpty else { return nil }
        let range = nativeWordRange(word, selection: selected, on: page, in: original, near: offset)
        let context = MediaLexicon.japaneseContext(in: text, utf16Offset: range?.location ?? offset)
        let input = range.map {
            let source = SourceText(documentID: documentID, revision: 0, unitID: unitID,
                                    kind: .pdfText, original: word)
            return DictionaryInput(source: source, entryPoint: .selection(original: TextSpan(0, $0.length)),
                                   sourceOffset: $0.location)
        }
        let request = MediaLexicon.lookupRequest(in: word, words: tokens, at: 0, japanese: context,
                                                  upperHalf: upperHalf, dictionaryInput: input)
        return (request, selected)
    }

    private static func nativeWordRange(_ word: String, selection: PDFSelection, on page: PDFPage,
                                        in original: NSString, near offset: Int) -> NSRange? {
        let length = word.utf16.count
        let bounds = selection.bounds(for: page)
        guard (1...512).contains(length), !bounds.isEmpty, !bounds.isInfinite else { return nil }
        // PDFKit can report a character next to the tapped word. Match its native
        // word selection to a unique occurrence with identical text and geometry.
        let start = max(0, offset - 96)
        let end = min(original.length, page.numberOfCharacters, offset + 96 + length)
        guard end - start >= length else { return nil }
        var match: NSRange?
        var cursor = start
        while end - cursor >= length {
            let search = NSRange(location: cursor, length: end - cursor)
            let range = original.range(of: word, options: .literal, range: search)
            guard range.location != NSNotFound else { break }
            if let candidate = page.selection(for: range),
               candidate.string?.utf16.elementsEqual(word.utf16) == true, candidate.bounds(for: page) == bounds {
                guard match == nil else { return nil }
                match = range
            }
            cursor = range.location + 1
        }
        return match
    }

    private static func withLineContext(_ request: LookupRequest, page: PDFPage, window: String, pageStart: Int,
                                        words: [MediaWord], hit: Int, offset: Int) -> LookupRequest {
        guard request.japanese == nil, let word = request.sourceWord,
              word.range(of: #"^\p{Latin}"#, options: .regularExpression) != nil else { return request }

        // PDFKit's line selection and extracted string need not describe the same range.
        // Verify each adjacent word against its own page-space bounds before joining it.
        func bounds(at index: Int) -> CGRect? {
            let local = NSRange(words[index].range, in: window)
            let range = NSRange(location: pageStart + local.location, length: local.length)
            guard NSMaxRange(range) <= page.numberOfCharacters,
                  let selection = page.selection(for: range), selection.string == words[index].term else { return nil }
            let rect = selection.bounds(for: page)
            return rect.isEmpty || rect.isInfinite ? nil : rect
        }

        func adjacent(_ first: Int, _ second: Int) -> Bool {
            let gap = window[words[first].range.upperBound..<words[second].range.lowerBound]
            guard !gap.isEmpty, gap.allSatisfy({ $0.isWhitespace && !$0.isNewline }),
                  let a = bounds(at: first), let b = bounds(at: second) else { return false }
            let height = min(a.height, b.height)
            return abs(a.midY - b.midY) <= height / 2 && a.midX < b.midX &&
                b.minX - a.maxX <= max(a.height, b.height)
        }

        var first = hit
        var last = hit
        while first > max(0, hit - 3), adjacent(first - 1, first) { first -= 1 }
        while last < min(words.count - 1, hit + 3), adjacent(last, last + 1) { last += 1 }
        let start = words[first].range.lowerBound
        let context = String(window[start..<words[last].range.upperBound])
        let startOffset = window[..<start].utf16.count
        let candidates = LatinTapContext(text: context, offset: offset - startOffset).candidates()
        guard candidates.last == word else { return request }
        let input = request.dictionaryInput.flatMap {
            DictionaryInput.tap(in: context, at: offset - startOffset, kind: .pdfText,
                                documentID: $0.source.documentID, unitID: $0.source.unitID,
                                sourceOffset: pageStart + startOffset)
        } ?? request.dictionaryInput
        return LookupRequest(candidates: candidates, upperHalf: request.upperHalf, japanese: nil, sourceWord: word,
                             dictionaryInput: input,
                             studyContext: StudyContext.atTap(in: context, offset: offset - startOffset))
    }

    static func validatedBounds(_ selection: DictionarySelection, on page: PDFPage, text: String) -> [CGRect]? {
        let original = text as NSString
        var matches: [CGRect] = []
        var visible = ""
        for range in selection.segments {
            guard range.location >= 0, range.location <= original.length, range.length > 0,
                  range.length <= original.length - range.location, NSMaxRange(range) <= page.numberOfCharacters,
                  let hit = page.selection(for: range), hit.selectionsByLine().count == 1,
                  let selected = hit.string,
                  selected.utf16.elementsEqual(original.substring(with: range).utf16) else { return nil }
            let box = hit.bounds(for: page)
            guard !box.isNull, !box.isEmpty, !box.isInfinite else { return nil }
            matches.append(box)
            visible += selected
        }
        return !matches.isEmpty && visible.utf16.elementsEqual(selection.text.utf16) ? matches : nil
    }
}

@MainActor
private struct PDFReaderSurface: UIViewRepresentable {
    let document: PDFDocument
    let dictionaryDocumentID: String
    let pageIndex: Int
    let direction: ReaderDirection
    let digest: Data?
    let savedPosition: PDFReadingPosition?
    let isActive: Bool
    let extracted: String
    let lines: [PDFRecognizedLine]
    let selected: PDFReaderHit?
    let statuses: [String: WordStudyStatus]
    let lookupCardFrame: CGRect
    let presentingDetails: Bool
    let dictionarySelection: DictionarySelection?
    let lookup: (LookupRequest, PDFReaderHit?) -> Void
    let moveLookupAnchor: (LookupAnchor?) -> Void
    let pageChanged: (Int) -> Void
    let positionChanged: (Int, PDFReadingPosition?) -> Void
    let dismissLookup: () -> Void
    let followExternalLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PDFPositionView {
        let view = PDFPositionView()
        view.displayMode = .singlePage
        view.displayDirection = .horizontal
        view.displaysRTL = direction.reversed
        view.usePageViewController(true, withViewOptions: nil)
        view.displayBox = .cropBox
        view.autoScales = true
        view.pageOverlayViewProvider = context.coordinator
        view.delegate = context.coordinator
        context.coordinator.attach(to: view)
        view.didLayout = { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.didLayout(view) }
        }
        return view
    }

    func updateUIView(_ view: PDFPositionView, context: Context) {
        context.coordinator.update(self, view: view)
    }

    static func dismantleUIView(_ view: PDFPositionView, coordinator: Coordinator) {
        view.didLayout = nil
        coordinator.detach(from: view)
    }

    @MainActor
    final class Coordinator: NSObject, PDFPageOverlayViewProvider, PDFViewDelegate, UIGestureRecognizerDelegate {
        private var source: PDFReaderSurface
        private let overlays = NSMapTable<PDFPage, PDFMarksView>.weakToWeakObjects()
        private weak var singleTap: UITapGestureRecognizer?
        private weak var doubleTap: UITapGestureRecognizer?
        private weak var pdfView: PDFView?
        private var anchorDisplayLink: CADisplayLink?
        private var anchorPosition: (page: PDFPage, pageRect: CGRect, viewRect: CGRect, viewport: CGRect)?
        private var updatingView = false
        private var pendingPosition: PDFReadingPosition?
        private var restoreTask: Task<Void, Never>?
        private var saveTask: Task<Void, Never>?
        private weak var observedScroll: UIScrollView?
        private var scrollObservation: NSKeyValueObservation?

        init(_ source: PDFReaderSurface) { self.source = source }

        func attach(to view: PDFView) {
            pdfView = view
            let single = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
            let double = UITapGestureRecognizer(target: self, action: #selector(followLink(_:)))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            for gesture in [single, double] {
                gesture.delegate = self
                view.addGestureRecognizer(gesture)
            }
            singleTap = single
            doubleTap = double
            NotificationCenter.default.addObserver(self, selector: #selector(pageDidChange(_:)),
                                                   name: .PDFViewPageChanged, object: view)
            NotificationCenter.default.addObserver(self, selector: #selector(scaleDidChange(_:)),
                                                   name: .PDFViewScaleChanged, object: view)
        }

        func detach(from view: PDFView) {
            savePosition(in: view)
            saveTask?.cancel()
            restoreTask?.cancel()
            scrollObservation = nil
            NotificationCenter.default.removeObserver(self, name: nil, object: view)
            stopTrackingAnchor()
        }

        func update(_ source: PDFReaderSurface, view: PDFView) {
            let documentChanged = view.document !== source.document
            let pageChanged = documentChanged || self.source.pageIndex != source.pageIndex
            let directionChanged = view.displaysRTL != source.direction.reversed
            let previousPage = self.source.document.page(at: self.source.pageIndex)
            let vocabularyChanged = pageChanged || self.source.statuses != source.statuses
            let becameActive = !self.source.isActive && source.isActive
            if documentChanged || (self.source.isActive && !source.isActive) { savePosition(in: view) }
            if pageChanged {
                saveTask?.cancel()
                restoreTask?.cancel()
                restoreTask = nil
                pendingPosition = documentChanged ? source.savedPosition : nil
            }
            self.source = source
            if pageChanged || directionChanged || source.selected == nil { stopTrackingAnchor() }
            updatingView = true
            defer { updatingView = false }
            if directionChanged { view.displaysRTL = source.direction.reversed }
            if documentChanged { view.document = source.document }
            if let page = source.document.page(at: source.pageIndex) {
                if (pageChanged || directionChanged), view.currentPage !== page { view.go(to: page) }
                if vocabularyChanged { view.highlightedSelections = vocabularySelections(on: page) }
                overlays.object(forKey: page)?.setNeedsDisplay()
            }
            if pageChanged, let previousPage { overlays.object(forKey: previousPage)?.setNeedsDisplay() }
            if pageChanged || becameActive { view.setNeedsLayout() }
        }

        func didLayout(_ view: PDFView) {
            guard view.window != nil, source.isActive, !updatingView else { return }
            observeScroll(in: view)
            guard pendingPosition != nil, restoreTask == nil,
                  view.currentPage === source.document.page(at: source.pageIndex) else { return }
            restoreTask = Task { [weak self, weak view] in
                guard !Task.isCancelled, let self, let view else { return }
                await restorePosition(in: view)
                if !Task.isCancelled { restoreTask = nil }
            }
        }

        private func pageScroll(in view: PDFView) -> UIScrollView? {
            let pageOverlay = view.currentPage.flatMap { overlays.object(forKey: $0) }
            var parent = pageOverlay?.superview ?? view.documentView?.superview
            while let candidate = parent, candidate !== view, !(candidate is UIScrollView) {
                parent = candidate.superview
            }
            guard let scroll = parent as? UIScrollView, scroll.isDescendant(of: view) else { return nil }
            return scroll
        }

        private func observeScroll(in view: PDFView) {
            let scroll = pageScroll(in: view)
            guard scroll !== observedScroll else { return }
            observedScroll = scroll
            scrollObservation = scroll?.observe(\.contentOffset) { [weak self, weak view] _, _ in
                Task { @MainActor in
                    if let view { self?.scheduleSave(in: view) }
                }
            }
        }

        @objc private func scaleDidChange(_ notification: Notification) {
            if let view = notification.object as? PDFView { scheduleSave(in: view) }
        }

        private func scheduleSave(in view: PDFView) {
            guard source.isActive, !updatingView, pendingPosition == nil else { return }
            saveTask?.cancel()
            saveTask = Task { [weak self, weak view] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, source.isActive, let view else { return }
                savePosition(in: view)
            }
        }

        private func savePosition(in view: PDFView) {
            guard !updatingView, pendingPosition == nil, !source.presentingDetails,
                  let digest = source.digest, let page = view.currentPage, view.document === source.document,
                  page === source.document.page(at: source.pageIndex), !view.bounds.isEmpty else { return }
            let crop = page.bounds(for: view.displayBox)
            let rendered = view.convert(crop, from: page)
            let position: PDFReadingPosition?
            if rendered.width <= view.bounds.width + 2, rendered.height <= view.bounds.height + 2 {
                position = nil
            } else {
                let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: page)
                let candidate = PDFReadingPosition(digest: digest, x: Double(center.x), y: Double(center.y),
                                                   scaleRelativeToFit: Double(view.scaleFactor / view.scaleFactorForSizeToFit))
                guard candidate.matches(digest, in: crop) else { return }
                position = candidate
            }
            let index = source.pageIndex
            let callback = source.positionChanged
            Task { callback(index, position) }
        }

        private func restorePosition(in view: PDFView) async {
            guard let position = pendingPosition, source.isActive, view.window != nil, !view.bounds.isEmpty,
                  let page = view.currentPage, page === source.document.page(at: source.pageIndex) else { return }
            let fit = view.scaleFactorForSizeToFit
            guard fit.isFinite, fit > 0 else { return }
            let crop = page.bounds(for: view.displayBox)
            let scale = min(view.maxScaleFactor, max(view.minScaleFactor, fit * CGFloat(position.scaleRelativeToFit)))
            guard let digest = source.digest, position.matches(digest, in: crop),
                  scale.isFinite, scale > 0, !userIsMovingPage(in: view) else {
                pendingPosition = nil
                return
            }
            view.scaleFactor = scale
            await Task.yield()
            guard !Task.isCancelled, source.isActive, view.currentPage === page else { return }
            pendingPosition = nil
            guard !userIsMovingPage(in: view) else { return }
            view.layoutDocumentView()
            view.layoutIfNeeded()
            observeScroll(in: view)
            let rendered = view.convert(crop, from: page)
            // A horizontal page controller can sit above the zooming page. Only pan a scroll view
            // whose overflowing content is the dimensions of this rendered page.
            if let scroll = observedScroll,
               rendered.width <= view.bounds.width + 2 || abs(scroll.contentSize.width - rendered.width) <= 32,
               rendered.height <= view.bounds.height + 2 || abs(scroll.contentSize.height - rendered.height) <= 32 {
                let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                let target = view.convert(position.point, from: page)
                let current = scroll.convert(center, from: view)
                let desired = scroll.convert(target, from: view)
                guard [desired.x, desired.y, current.x, current.y].allSatisfy(\.isFinite) else { return }
                let inset = scroll.adjustedContentInset
                let maximumX = max(-inset.left, scroll.contentSize.width - scroll.bounds.width + inset.right)
                let maximumY = max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
                let offset = CGPoint(x: min(maximumX, max(-inset.left, scroll.contentOffset.x + desired.x - current.x)),
                                     y: min(maximumY, max(-inset.top, scroll.contentOffset.y + desired.y - current.y)))
                scroll.setContentOffset(offset, animated: false)
            } else {
                let visible = view.convert(view.bounds, to: page)
                let target = visible.offsetBy(dx: position.point.x - visible.midX, dy: position.point.y - visible.midY)
                    .intersection(crop)
                if !target.isEmpty { view.go(to: target, on: page) }
            }
        }

        private func userIsMovingPage(in view: PDFView) -> Bool {
            guard let scroll = pageScroll(in: view) else { return false }
            return scroll.isTracking || scroll.isDecelerating || scroll.isZooming
        }

        private func recognizedSelectionBounds() -> [CGRect]? {
            guard let selected = source.dictionarySelection,
                  selected.input.source.kind == .pdfOCR,
                  selected.input.source.documentID == source.dictionaryDocumentID,
                  let line = source.lines.first(where: {
                      $0.words.contains { $0.request.dictionaryInput?.source.unitID == selected.input.source.unitID }
                  }) else { return nil }
            let original = line.text as NSString
            var visible = ""
            var boxes: [CGRect] = []
            for segment in selected.segments {
                guard segment.length > 0, NSMaxRange(segment) <= original.length else { return nil }
                let words = line.words.filter {
                    segment.location <= $0.range.location && NSMaxRange($0.range) <= NSMaxRange(segment)
                }
                guard let first = words.first, let last = words.last,
                      first.range.location == segment.location, NSMaxRange(last.range) == NSMaxRange(segment) else {
                    return nil
                }
                // Vision supplies boxes only for recognized words. Require every unboxed gap to be whitespace.
                var end = segment.location
                for word in words {
                    let gap = NSRange(location: end, length: word.range.location - end)
                    guard original.substring(with: gap).allSatisfy(\.isWhitespace) else { return nil }
                    boxes.append(word.bounds)
                    end = NSMaxRange(word.range)
                }
                visible += original.substring(with: segment)
            }
            return !boxes.isEmpty && visible == selected.text ? boxes : nil
        }

        private func vocabularySelections(on page: PDFPage) -> [PDFSelection] {
            guard !source.extracted.isEmpty else { return [] }
            return MediaLexicon.words(in: source.extracted).compactMap { word in
                let status = source.statuses[MediaLexicon.key(word.term)]
                guard let status else { return nil }
                let range = NSRange(word.range, in: source.extracted)
                guard range.length > 0, NSMaxRange(range) <= page.numberOfCharacters,
                      let selection = page.selection(for: range),
                      selection.string == word.term else { return nil }
                selection.color = UIColor(status.color).withAlphaComponent(0.28)
                return selection
            }
        }

        @objc func tap(_ sender: UITapGestureRecognizer) {
            guard sender.state == .ended, !source.presentingDetails, let view = sender.view as? PDFView,
                  let page = view.page(for: sender.location(in: view), nearest: false),
                  page === source.document.page(at: source.pageIndex) else { return }
            let location = sender.location(in: view)
            let point = view.convert(location, to: page)
            let upperHalf = location.y < view.bounds.midY
            if !source.extracted.isEmpty {
                guard let (request, selection) = PDFTextHit.at(point, on: page, text: source.extracted,
                                                               upperHalf: upperHalf, documentID: source.dictionaryDocumentID,
                                                               unitID: String(source.pageIndex)) else {
                    source.dismissLookup()
                    return
                }
                lookUp(request, hit: .embedded(selection), point: point, in: view, page: page)
            } else if let hit = source.lines.lazy.compactMap({ line in
                line.words.first { $0.bounds.contains(point) }.map { (line.text, $0) }
            }).first {
                let (text, word) = hit
                let request = LookupRequest(candidates: word.request.candidates, upperHalf: upperHalf,
                                            japanese: word.request.japanese, sourceWord: word.request.sourceWord,
                                            dictionaryInput: word.request.dictionaryInput,
                                            studyContext: StudyContext.atTap(in: text, offset: word.range.location))
                lookUp(request, hit: .recognized(word.bounds), point: point, in: view, page: page)
            } else {
                source.dismissLookup()
            }
        }

        private func lookUp(_ request: LookupRequest, hit: PDFReaderHit, point: CGPoint, in view: PDFView, page: PDFPage) {
            var pageRect = hit.bounds(on: page, at: point)
            var viewRect = pageRect.isEmpty || pageRect.isInfinite ? CGRect.null : view.convert(pageRect, from: page)
            var anchor = PDFLookupGeometry.anchor(for: viewRect, in: view.bounds)
            if anchor == nil {
                let tap = view.convert(point, from: page)
                viewRect = CGRect(x: tap.x - 1, y: tap.y - 1, width: 2, height: 2)
                pageRect = view.convert(viewRect, to: page)
                anchor = PDFLookupGeometry.anchor(for: viewRect, in: view.bounds)
            }
            stopTrackingAnchor()
            if anchor != nil {
                anchorPosition = (page, pageRect, viewRect, view.bounds)
                // Track the displayed point while the card is open without touching PDFKit's pan or zoom gestures.
                let link = CADisplayLink(target: self, selector: #selector(checkAnchorPosition(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 15)
                link.add(to: .main, forMode: .common)
                anchorDisplayLink = link
            }
            source.lookup(LookupRequest(candidates: request.candidates, upperHalf: request.upperHalf,
                                        japanese: request.japanese, anchor: anchor, sourceWord: request.sourceWord,
                                        dictionaryInput: request.dictionaryInput, studyContext: request.studyContext), hit)
        }

        func stopTrackingAnchor() {
            anchorDisplayLink?.invalidate()
            anchorDisplayLink = nil
            anchorPosition = nil
        }

        @objc private func checkAnchorPosition(_ link: CADisplayLink) {
            guard let view = pdfView, let position = anchorPosition else {
                stopTrackingAnchor()
                return
            }
            guard view.currentPage === position.page else {
                stopTrackingAnchor()
                source.moveLookupAnchor(nil)
                return
            }
            let current = view.convert(position.pageRect, from: position.page)
            let original = position.viewRect
            let tolerance: CGFloat = 2
            if view.bounds != position.viewport ||
                abs(current.minX - original.minX) > tolerance || abs(current.maxX - original.maxX) > tolerance ||
                abs(current.minY - original.minY) > tolerance || abs(current.maxY - original.maxY) > tolerance {
                anchorPosition = (position.page, position.pageRect, current, view.bounds)
                // Layout can change while the card presents its definition or deck editor.
                source.moveLookupAnchor(PDFLookupGeometry.anchor(for: current, in: view.bounds))
            }
        }

        @objc private func pageDidChange(_ notification: Notification) {
            guard !updatingView, !source.presentingDetails, let view = notification.object as? PDFView else { return }
            Task { @MainActor [weak self, weak view] in
                guard let self, !source.presentingDetails, let view, let page = view.currentPage,
                      view.document === source.document else { return }
                let index = source.document.index(for: page)
                guard index != source.pageIndex, (0..<source.document.pageCount).contains(index) else { return }
                source.pageChanged(index)
            }
        }

        private func link(at location: CGPoint, in view: PDFView) -> PDFAnnotation? {
            guard let page = view.page(for: location, nearest: false) else { return nil }
            let point = view.convert(location, to: page)
            return page.annotations.reversed().first {
                $0.bounds.contains(point) && ($0.destination != nil || $0.action is PDFActionGoTo || $0.action is PDFActionURL)
            }
        }

        @objc private func followLink(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view as? PDFView,
                  let link = link(at: gesture.location(in: view), in: view) else { return }
            source.dismissLookup()
            if let destination = (link.action as? PDFActionGoTo)?.destination ?? link.destination,
               let page = destination.page, page.document === view.document {
                view.go(to: destination)
            } else if let url = (link.action as? PDFActionURL)?.url {
                if let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme) {
                    source.followExternalLink(url)
                }
            }
        }

        // External actions are opened by the reader's double-tap recognizer.
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard let view = gestureRecognizer.view as? PDFView, !source.presentingDetails else { return false }
            let location = touch.location(in: view)
            let overlayPoint = CGPoint(x: location.x - view.bounds.minX, y: location.y - view.bounds.minY)
            guard !source.lookupCardFrame.contains(overlayPoint) else { return false }
            return gestureRecognizer !== doubleTap || link(at: location, in: view) != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let otherTap = otherGestureRecognizer as? UITapGestureRecognizer,
                  otherTap !== singleTap, otherTap !== doubleTap,
                  let root = gestureRecognizer.view, let target = otherTap.view,
                  target === root || target.isDescendant(of: root) else { return false }
            // Our taps get first refusal on PDFKit's tap handlers. Pan, pinch and long press stay native.
            return gestureRecognizer === doubleTap || otherTap.numberOfTapsRequired == 1
        }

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
                        let color: UIColor = status.map { UIColor($0.color) } ?? .systemGray
                        if status != nil {
                            context.setFillColor(color.withAlphaComponent(0.25).cgColor)
                            context.fill(box)
                        }
                        context.setStrokeColor(color.withAlphaComponent(0.65).cgColor)
                        context.setLineWidth(0.8)
                        context.setLineDash(phase: 0, lengths: status?.dash ?? [])
                        context.stroke(box)
                    }
                }
                guard let selected = source.selected else { return }
                let bounds: [CGRect]
                switch selected {
                case .embedded(let selection):
                    if let resolved = source.dictionarySelection,
                       resolved.input.source.kind == .pdfText,
                       resolved.input.source.documentID == source.dictionaryDocumentID,
                       resolved.input.source.unitID == String(source.pageIndex),
                       let ranges = PDFTextHit.validatedBounds(resolved, on: page, text: source.extracted) {
                        bounds = ranges
                    } else {
                        bounds = selection.selectionsByLine().map { $0.bounds(for: page) }
                    }
                case .recognized(let box):
                    bounds = recognizedSelectionBounds() ?? [box]
                }
                context.setFillColor(UIColor.systemBlue.withAlphaComponent(0.32).cgColor)
                for box in bounds where !box.isNull && !box.isEmpty {
                    context.fill(overlay.convert(view.convert(box, from: page), from: view))
                }
            }
            overlays.setObject(overlay, forKey: page)
            return overlay
        }
    }
}

@MainActor
private final class PDFPositionView: PDFView {
    var didLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        didLayout?()
    }
}

@MainActor
private final class PDFMarksView: UIView {
    var drawMarks: ((CGContext) -> Void)?

    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { drawMarks?(context) }
    }
}
