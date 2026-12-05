import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
final class PublicationSchemeHandler: NSObject, WKURLSchemeHandler {
    private let assets: [String: PublicationAsset]
    private let pages: Set<String>
    let containsOCRText: Bool
    let epubDigest: Data?

    init(_ book: LocalPublication) {
        assets = book.assets
        containsOCRText = book.containsOCRText
        epubDigest = book.epubDigest
        pages = Set(book.pages)
    }

    func permitsPage(_ address: URL?) -> Bool {
        guard let address, let path = PublicationPath.path(of: address) else { return false }
        return pages.contains(path)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.httpMethod == "GET", let url = task.request.url,
              let path = PublicationPath.path(of: url), let asset = assets[path] else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let encoding = asset.mimeType.hasPrefix("text/") ? "utf-8" : nil
        let response = URLResponse(url: url, mimeType: asset.mimeType,
                                   expectedContentLength: asset.data.count, textEncodingName: encoding)
        task.didReceive(response)
        task.didReceive(asset.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@MainActor
struct ReaderEntryView: View {
    let library: LibraryModel
    let catalog: ReaderLibrary
    let isActive: Bool
    var showTestFixtures = false
    var initialEntry: ReaderLibraryEntry?

    private struct OpenBook: Identifiable {
        let id = UUID()
        let publication: LocalPublication
        let browser: BrowserController
        let startingPage: Int
        let entry: ReaderLibraryEntry?
        let epubWriter: EPUBPositionWriter?

        var startingPosition: EPUBReadingPosition? {
            guard entry?.pagePath == publication.pages[startingPage] else { return nil }
            return entry?.epubPosition
        }
    }

    private struct Descriptor {
        let title: String
        let bytes: Data
        let bookmark: Data?
    }

    @State private var opened: OpenBook?
    @State private var descriptor: Descriptor?
    @State private var importing = false
    @State private var showingFiles = false
    @State private var choosingImages = false
    @State private var error: String?
    @State private var importer = PublicationImporter()
    @State private var attemptedReopen = false
    @State private var requestedReopen: ReaderLibraryEntry?
    @State private var reopening: UUID?

    var body: some View {
        Group {
            if importing || reopening != nil {
                ProgressView("Opening publication…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let descriptor {
                ContentUnavailableView {
                    Label("Choose companion images", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Select the folder containing the page images for \(descriptor.title).")
                } actions: {
                    Button("Choose images folder") {
                        pickFiles(images: true)
                    }
                    .buttonStyle(.glass)
                    Button("Cancel") { self.descriptor = nil }
                }
            } else if let opened {
                LocalPublicationView(book: opened.publication, library: library, isActive: isActive,
                                     browser: opened.browser, startingPage: opened.startingPage,
                                     startingPosition: opened.startingPosition,
                                     savedDirection: opened.entry?.direction, positionChanged: { index in
                    rememberPosition(index, in: opened)
                }, directionChanged: { direction in
                    if let id = opened.entry?.id { catalog.update(id) { $0.direction = direction } }
                })
                .id(opened.id)
            } else {
                ContentUnavailableView {
                    Label("Read a local publication", systemImage: "book")
                } description: {
                    Text("Open a DRM-free EPUB or a Mokuro volume with its page images. Tap words to look them up.")
                } actions: {
                    if !attemptedReopen, let resume = catalog.entries.first(where: {
                        [.epub, .mokuroFolder, .mokuroFiles].contains($0.kind)
                    }) {
                        Button("Resume \(resume.title)") { requestedReopen = resume }
                            .buttonStyle(.glassProminent)
                            .accessibilityIdentifier("reader.resume")
                    }
                    Button("Open Files") { pickFiles() }
                        .buttonStyle(.glass)
                    #if DEBUG
                    if showTestFixtures {
                        Button("Open test EPUB") { openFixture("TestReader", extension: "epub") }
                        Button("Open test overlay EPUB") { openFixture("TestReaderOverlay", extension: "epub") }
                        Button("Open test Mokuro") { openFixture("TestMokuro", extension: nil) }
                    }
                    #endif
                }
            }
        }
        .navigationTitle(opened?.publication.title ?? "EPUB & Mokuro")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if opened != nil && descriptor == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Open another publication", systemImage: "folder") { pickFiles() }
                        .disabled(importing || reopening != nil)
                }
            }
        }
        .task(id: requestedReopen?.id) {
            guard let entry = requestedReopen ?? (attemptedReopen ? nil : initialEntry) else { return }
            await reopen(entry)
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: choosingImages ? [.folder] : [.epub, .folder, Self.mokuroType]) { result in
            switch result {
            case .success(let url): open(url, images: choosingImages)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .alert("Open publication", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private static let mokuroType = UTType(importedAs: "org.browlingo.mokuro", conformingTo: .json)

    private func pickFiles(images: Bool = false) {
        choosingImages = images
        showingFiles = true
    }

    #if DEBUG
    private func openFixture(_ name: String, extension fileExtension: String?) {
        guard let url = Bundle.main.url(forResource: name, withExtension: fileExtension) else {
            error = "Missing reader test fixture."
            return
        }
        open(url, images: false)
    }
    #endif

    private func open(_ url: URL, images: Bool) {
        guard !importing, reopening == nil else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                let book: LocalPublication
                let kind: ReaderLibraryEntry.Kind
                let source: Data?
                var companion: Data?
                if images, let descriptor {
                    book = try await importer.mokuro(url, descriptor: descriptor.bytes, name: descriptor.title)
                    kind = .mokuroFiles
                    source = descriptor.bookmark
                    companion = await importer.bookmark(for: url)
                } else if try await importer.isDirectory(url) {
                    book = try await importer.mokuro(url)
                    kind = .mokuroFolder
                    source = await importer.bookmark(for: url)
                } else {
                    switch url.pathExtension.lowercased() {
                    case "epub":
                        book = try await importer.epub(url)
                        kind = .epub
                        source = await importer.bookmark(for: url)
                    case "mokuro":
                        let name = url.deletingPathExtension().lastPathComponent
                        let data = try await importer.mokuroDescriptor(url)
                        descriptor = Descriptor(title: name, bytes: data, bookmark: await importer.bookmark(for: url))
                        return
                    default:
                        throw PublicationError.unsupported
                    }
                }
                descriptor = nil
                var entry: ReaderLibraryEntry?
                if let source, kind != .mokuroFiles || companion != nil {
                    entry = catalog.open(kind, title: book.title, source: source, companion: companion)
                } else {
                    error = MediaReaderError.unavailable.localizedDescription
                }
                present(book, entry: entry)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func reopen(_ entry: ReaderLibraryEntry) async {
        let owner = library.readerCatalogOwner
        guard !importing, (try? owner.checkCurrent(catalog)) != nil else { return }
        let attempt = UUID()
        reopening = attempt
        defer { if reopening == attempt { reopening = nil } }
        do {
            let book = try await importer.reopen(entry)
            try owner.checkCurrent(catalog)
            guard reopening == attempt else { return }
            let current = entry.kind == .epub ? try catalog.reopenedEPUBEntry(entry, digest: book.epubDigest) : entry
            catalog.opened(current)
            present(book, entry: current)
        } catch is CancellationError {
            return
        } catch {
            guard reopening == attempt, (try? owner.checkCurrent(catalog)) != nil else { return }
            self.error = "\(MediaReaderError.unavailable.localizedDescription) \(error.localizedDescription)"
        }
        if initialEntry != nil { attemptedReopen = true }
        requestedReopen = nil
    }

    private func present(_ book: LocalPublication, entry: ReaderLibraryEntry?) {
        let browser = BrowserController(publication: PublicationSchemeHandler(book))
        browser.webView.allowsBackForwardNavigationGestures = false
        var epubWriter: EPUBPositionWriter?
        if entry?.kind == .epub, let id = entry?.id, let digest = book.epubDigest {
            epubWriter = library.readerCatalogOwner.epubPositionWriter(for: id, in: catalog, digest: digest)
            let pages = book.pages
            browser.onEPUBPosition = { [epubWriter, weak browser] path, position in
                guard let index = pages.firstIndex(of: path) else { return }
                epubWriter?.save(page: index, path: path, change: .text(position),
                                 userInitiated: browser?.epubPositionFollowsUserInput == true)
            }
        }
        opened = OpenBook(publication: book, browser: browser, startingPage: entry?.position(in: book.pages) ?? 0,
                          entry: entry, epubWriter: epubWriter)
    }

    private func rememberPosition(_ index: Int, in book: OpenBook) {
        guard opened?.id == book.id, let id = book.entry?.id,
              book.publication.pages.indices.contains(index) else { return }
        if let writer = book.epubWriter {
            let userInitiated = book.browser.epubPositionFollowsUserInput
            #if DEBUG && targetEnvironment(simulator)
            let isReopen = initialEntry?.id == id
            let probe = library.readerCatalogOwner.needsFixtureEPUBOrderCheck(book: book.publication,
                                                                               page: index, reopened: isReopen)
            let previousChapter = probe ? catalog.entries.first(where: { $0.id == id })?.pagePath : nil
            #endif
            let path = book.publication.pages[index]
            writer.save(page: index, path: path, change: .chapter, userInitiated: userInitiated)
            #if DEBUG && targetEnvironment(simulator)
            if probe {
                let currentChapter = catalog.entries.first(where: { $0.id == id })?.pagePath
                library.readerCatalogOwner.checkFixtureEPUBOrder(book: book.publication, reopened: isReopen,
                                                                  userInitiated: userInitiated,
                                                                  nativeChapterChanged: previousChapter != path && currentChapter == path)
            }
            #endif
            return
        }
        catalog.update(id) {
            if $0.pagePath != book.publication.pages[index] { $0.epubPosition = nil }
            $0.page = index
            $0.pagePath = book.publication.pages[index]
        }
    }
}

@MainActor
private struct LocalPublicationView: View {
    private struct LookupPaintRequest: Equatable {
        let selection: DictionarySelection
        let viewport: Int
    }

    let book: LocalPublication
    let library: LibraryModel
    let isActive: Bool

    let browser: BrowserController
    let startingPosition: EPUBReadingPosition?
    let positionChanged: (Int) -> Void
    let directionChanged: (ReaderDirection) -> Void

    @State private var page: Int
    @State private var direction: ReaderDirection
    @State private var pageSwipe = PublicationPageSwipe()
    @State private var lookupAnchor: LookupAnchor?
    @State private var lookupPaint: (request: LookupPaintRequest, anchors: [LookupAnchor])?
    @State private var preparationFailed = false
    @State private var highlightsEnabled = false
    @Environment(\.scenePhase) private var scenePhase

    init(book: LocalPublication, library: LibraryModel, isActive: Bool, browser: BrowserController,
         startingPage: Int, startingPosition: EPUBReadingPosition?, savedDirection: ReaderDirection?,
         positionChanged: @escaping (Int) -> Void,
         directionChanged: @escaping (ReaderDirection) -> Void) {
        self.book = book
        self.library = library
        self.isActive = isActive
        self.browser = browser
        self.startingPosition = startingPosition
        self.positionChanged = positionChanged
        self.directionChanged = directionChanged
        _page = State(initialValue: startingPage)
        _direction = State(initialValue: savedDirection ?? ReaderDirection.appDefault)
    }

    var body: some View {
        let paintRequest = lookupPaintRequest
        VStack(spacing: 0) {
            PageWordHighlights(browser: browser, library: library, enabled: highlightsEnabled, isActive: isActive) { marks in
                GeometryReader { _ in
                    WebContent(view: browser.webView)
                        .accessibilityIdentifier("reader.web")
                        .overlay {
                            if !marks.isEmpty { PageHighlightOverlay(marks: marks) }
                        }
                        .overlay { epubLookupOverlay(for: paintRequest) }
                        .overlay {
                            if preparationFailed || browser.error != nil {
                                ContentUnavailableView("Page unavailable", systemImage: "book.closed",
                                                       description: Text(browser.error ?? PublicationError.networkProtection.localizedDescription))
                            } else if !browser.hasOpenedPage {
                                ProgressView("Preparing offline reader…")
                            }
                        }
                        .modifier(MediaLookupOverlay(library: library, isActive: isActive,
                                                     anchor: lookupAnchor,
                                                     insets: browser.webView.scrollView.adjustedContentInset,
                                                     close: browser.resetReading))
                }
            }
            HStack(spacing: 12) {
                HStack {
                    Button("Previous page", systemImage: direction.previousIcon) { show(page - 1) }
                        .labelStyle(.iconOnly)
                        .disabled(page == 0)
                    Text("\(page + 1) of \(book.pages.count)")
                        .font(.subheadline.monospacedDigit())
                        .accessibilityIdentifier("reader.position")
                        #if DEBUG && targetEnvironment(simulator)
                        .accessibilityValue(Text(verbatim: library.readerCatalogOwner.fixtureEPUBOrderReceipt),
                                            isEnabled: !library.readerCatalogOwner.fixtureEPUBOrderReceipt.isEmpty)
                        #endif
                    Button("Next page", systemImage: direction.nextIcon) { show(page + 1) }
                        .labelStyle(.iconOnly)
                        .disabled(page == book.pages.count - 1)
                }
                .environment(\.layoutDirection, direction.reversed ? .rightToLeft : .leftToRight)
                .frame(maxWidth: .infinity)

                Button(highlightsEnabled ? "Turn Word Highlights Off" : "Turn Word Highlights On", systemImage: "highlighter") {
                    highlightsEnabled.toggle()
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("reader.highlights")
            }
            .buttonStyle(.glass)
            .disabled(!browser.hasOpenedPage)
            .padding(.horizontal)
            .padding(.vertical, 7)
        }
        .background { PublicationNavigationSwipeScope(isActive: isActive) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { ReaderDirectionMenu(direction: $direction) }
            #if DEBUG
            if ProcessInfo.processInfo.environment["BROWLINGO_TEST_LIBRARY"] != nil, book.pages == ["EPUB/Text/overlay.xhtml"],
               book.title == "Overlay fixture" {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Overlay fixture controls") {
                        Button("Load fixture font") {
                            Task {
                                _ = try? await browser.webView.callAsyncJavaScript(
                                    "document.querySelector('.advance')?.classList.add('use-wide');", arguments: [:], in: nil,
                                    contentWorld: .world(name: "BrowLingoEPUBOverlayFixture")
                                )
                            }
                        }
                        Button("Zoom fixture page") {
                            let scroll = browser.webView.scrollView
                            scroll.setZoomScale(min(scroll.maximumZoomScale, scroll.zoomScale * 1.25), animated: false)
                        }
                    }
                    .accessibilityIdentifier("reader.overlay-fixture-controls")
                }
            }
            #endif
        }
        .onChange(of: direction) { _, next in directionChanged(next) }
        .onAppear {
            pageSwipe.attach(to: browser.webView) { swipedRight in
                if isActive && browser.hasOpenedPage { show(page + (swipedRight == direction.reversed ? 1 : -1)) }
            }
            if let current = browser.page { updatePosition(current.url) }
            if isActive { listenForLookup() }
        }
        .onChange(of: isActive) { _, active in
            if active {
                listenForLookup()
            } else {
                browser.saveEPUBPosition(immediately: true)
                browser.onLookup = nil
                browser.resetReading()
                library.lookup(nil)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { browser.saveEPUBPosition(immediately: true) }
        }
        .onChange(of: library.activeProfile?.id) { _, _ in
            highlightsEnabled = false
            browser.resetReading()
        }
        .onChange(of: browser.page) { _, current in
            guard let current else { return }
            updatePosition(current.url)
            positionChanged(page)
        }
        .onChange(of: isActive ? library.popup?.selection : nil) { previous, selection in
            if book.containsOCRText || selection == nil {
                browser.updateDictionarySelection(selection, replacing: previous)
            }
        }
        .task(id: paintRequest) {
            guard let paintRequest else { return }
            let anchors = await browser.epubLookupAnchors(paintRequest.selection)
            guard !Task.isCancelled, paintRequest == lookupPaintRequest else { return }
            lookupPaint = (paintRequest, anchors)
        }
        .onChange(of: browser.viewportRevision) { _, _ in
            // A scroll, zoom, or the deck editor's keyboard can invalidate the WebView rectangle.
            // Keep the active lookup and its sheets while the preview falls back to the viewport edge.
            if lookupAnchor != nil { lookupAnchor = nil }
        }
        .onDisappear {
            browser.saveEPUBPosition(immediately: true)
            pageSwipe.detach()
            browser.onLookup = nil
            if isActive { library.lookup(nil) }
        }
        .task {
            guard !browser.hasOpenedPage else { return }
            do {
                try await browser.preparePublication()
                try Task.checkCancellation()
                browser.openPublicationPage(book.pages[page], restoring: startingPosition)
            } catch is CancellationError {} catch {
                preparationFailed = true
            }
        }
    }

    private func updatePosition(_ url: URL) {
        if let path = PublicationPath.path(of: url),
           book.pages[page] != path, let destination = book.pages.firstIndex(of: path) {
            page = destination
        }
    }

    private var lookupPaintRequest: LookupPaintRequest? {
        guard isActive, !book.containsOCRText, let selection = library.popup?.selection else { return nil }
        return LookupPaintRequest(selection: selection, viewport: browser.viewportRevision)
    }

    @ViewBuilder
    private func epubLookupOverlay(for request: LookupPaintRequest?) -> some View {
        if let request, let lookupPaint, lookupPaint.request == request {
            let viewport = browser.webView.bounds.inset(by: browser.webView.scrollView.adjustedContentInset)
            let tint = Color(red: 0.15, green: 0.52, blue: 1).opacity(0.3)
            Canvas { context, _ in
                for anchor in lookupPaint.anchors {
                    context.fill(Path(anchor.rect(in: viewport)), with: .color(tint))
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func listenForLookup() {
        let anchor = $lookupAnchor
        browser.onLookup = { [weak library] request in
            anchor.wrappedValue = request?.anchor
            library?.lookup(request)
        }
    }

    private func show(_ index: Int) {
        guard book.pages.indices.contains(index) else { return }
        page = index
        browser.openPublicationPage(book.pages[index], userInitiated: true)
    }
}

@MainActor
private struct PublicationNavigationSwipeScope: UIViewRepresentable {
    let isActive: Bool

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.isReaderActive = isActive
        view.updateNavigationGesture()
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.restoreNavigationGesture()
    }

    final class Probe: UIView {
        var isReaderActive = false
        private weak var contentPop: UIGestureRecognizer?
        private var wasEnabled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateNavigationGesture()
        }

        func updateNavigationGesture() {
            guard isReaderActive, window != nil else {
                restoreNavigationGesture()
                return
            }
            let navigation = sequence(first: self as UIResponder, next: { $0.next })
                .compactMap { $0 as? UIViewController }
                .compactMap { ($0 as? UINavigationController) ?? $0.navigationController }
                .first
            let gesture = navigation?.interactiveContentPopGestureRecognizer
            guard gesture !== contentPop else { return }
            restoreNavigationGesture()
            guard let gesture else { return }
            // Interior swipes turn pages. UIKit's separate screen-edge gesture still goes back.
            contentPop = gesture
            wasEnabled = gesture.isEnabled
            gesture.isEnabled = false
        }

        func restoreNavigationGesture() {
            contentPop?.isEnabled = wasEnabled
            contentPop = nil
        }
    }
}

@MainActor
private final class PublicationPageSwipe: NSObject, UIGestureRecognizerDelegate {
    private weak var webView: WKWebView?
    private var action: ((Bool) -> Void)?
    private var gestures: [UISwipeGestureRecognizer] = []

    func attach(to webView: WKWebView, action: @escaping (Bool) -> Void) {
        detach()
        self.webView = webView
        self.action = action
        for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
            let gesture = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            gesture.direction = direction
            gesture.delegate = self
            gesture.cancelsTouchesInView = false
            webView.addGestureRecognizer(gesture)
            gestures.append(gesture)
        }
    }

    func detach() {
        for gesture in gestures { webView?.removeGestureRecognizer(gesture) }
        gestures.removeAll()
        action = nil
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        action?(gesture.direction == .right)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let scroll = webView?.scrollView else { return false }
        return scroll.zoomScale <= scroll.minimumZoomScale + 0.01 &&
            scroll.contentSize.width <= scroll.bounds.width + 1
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer is UIScreenEdgePanGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer === webView?.scrollView.panGestureRecognizer
    }
}
