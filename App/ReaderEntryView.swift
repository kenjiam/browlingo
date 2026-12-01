import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
final class PublicationSchemeHandler: NSObject, WKURLSchemeHandler {
    private let assets: [String: PublicationAsset]
    private let pages: Set<String>

    init(_ book: LocalPublication) {
        assets = book.assets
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
    let isActive: Bool
    var showTestFixtures = false

    private struct OpenBook: Identifiable {
        let id = UUID()
        let publication: LocalPublication
        let browser: BrowserController
        let startingPage: Int
        let resumeFile: URL?
    }

    private struct Descriptor {
        let title: String
        let bytes: Data
        let bookmark: Data?
    }

    @State private var opened: OpenBook?
    @State private var resume: PublicationResume?
    @State private var descriptor: Descriptor?
    @State private var importing = false
    @State private var showingFiles = false
    @State private var choosingImages = false
    @State private var error: String?
    @State private var importer = PublicationImporter()

    var body: some View {
        Group {
            if importing {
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
                                     browser: opened.browser, startingPage: opened.startingPage) { index in
                    rememberPosition(index, in: opened)
                }
                .id(opened.id)
            } else {
                ContentUnavailableView {
                    Label("Read a local publication", systemImage: "book")
                } description: {
                    Text("Open a DRM-free EPUB or a Mokuro volume with its page images. Tap words to look them up.")
                } actions: {
                    if let resume {
                        Button("Resume \(resume.title)") { reopen(resume) }
                            .buttonStyle(.glassProminent)
                            .accessibilityIdentifier("reader.resume")
                    }
                    Button("Open Files") { pickFiles() }
                        .buttonStyle(.glass)
                    #if DEBUG
                    if showTestFixtures {
                        Button("Open test EPUB") { openFixture("TestReader", extension: "epub") }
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
                        .disabled(importing)
                }
            }
        }
        .onAppear {
            if opened == nil, let file = library.publicationResumeFile {
                resume = PublicationResume.load(from: file)
            }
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
        guard !importing else { return }
        let resumeFile = library.publicationResumeFile
        importing = true
        Task {
            defer { importing = false }
            do {
                let book: LocalPublication
                let kind: PublicationResume.Kind
                let source: Data?
                var companion: Data?
                if images, let descriptor {
                    book = try await importer.mokuro(url, descriptor: descriptor.bytes, name: descriptor.title)
                    kind = .mokuroFiles
                    source = descriptor.bookmark
                    companion = await importer.bookmark(for: url)
                } else if url.hasDirectoryPath {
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
                var savedTo: URL?
                if let source, let resumeFile {
                    let entry = PublicationResume(kind: kind, source: source, images: companion,
                                                  title: String(decoding: book.title.utf8.prefix(600), as: UTF8.self),
                                                  index: 0, path: book.pages[0])
                    if (try? entry.save(to: resumeFile)) != nil {
                        resume = entry
                        savedTo = resumeFile
                    }
                }
                present(book, at: 0, resumeFile: savedTo)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func reopen(_ entry: PublicationResume) {
        guard !importing, let file = library.publicationResumeFile else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                let book = try await importer.reopen(entry)
                present(book, at: entry.startingIndex(in: book), resumeFile: file)
            } catch {
                self.error = "The last publication is unavailable. Open it again from Files."
            }
        }
    }

    private func present(_ book: LocalPublication, at index: Int, resumeFile: URL?) {
        let browser = BrowserController(publication: PublicationSchemeHandler(book))
        opened = OpenBook(publication: book, browser: browser, startingPage: index, resumeFile: resumeFile)
    }

    private func rememberPosition(_ index: Int, in book: OpenBook) {
        guard opened?.id == book.id, var entry = resume, let file = book.resumeFile,
              book.publication.pages.indices.contains(index) else { return }
        let path = book.publication.pages[index]
        guard entry.index != index || entry.path != path else { return }
        entry.index = index
        entry.path = path
        if (try? entry.save(to: file)) != nil { resume = entry }
    }
}

@MainActor
private struct LocalPublicationView: View {
    let book: LocalPublication
    let library: LibraryModel
    let isActive: Bool

    let browser: BrowserController
    let positionChanged: (Int) -> Void

    @State private var page: Int
    @State private var preparationFailed = false
    @State private var highlightsEnabled = false

    init(book: LocalPublication, library: LibraryModel, isActive: Bool, browser: BrowserController,
         startingPage: Int, positionChanged: @escaping (Int) -> Void) {
        self.book = book
        self.library = library
        self.isActive = isActive
        self.browser = browser
        self.positionChanged = positionChanged
        _page = State(initialValue: startingPage)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageWordHighlights(browser: browser, library: library, enabled: highlightsEnabled, isActive: isActive) { marks in
                GeometryReader { geometry in
                    WebContent(view: browser.webView)
                        .accessibilityIdentifier("reader.web")
                        .overlay {
                            if !marks.isEmpty { PageHighlightOverlay(marks: marks) }
                        }
                        .overlay {
                            if preparationFailed || browser.error != nil {
                                ContentUnavailableView("Page unavailable", systemImage: "book.closed",
                                                       description: Text(browser.error ?? PublicationError.networkProtection.localizedDescription))
                            } else if !browser.hasOpenedPage {
                                ProgressView("Preparing offline reader…")
                            }
                        }
                        .overlay(alignment: library.popup?.request.upperHalf == false ? .top : .bottom) {
                            if isActive, let popup = library.popup {
                                DictionaryPopupView(popup: popup, library: library, close: browser.resetReading)
                                    .frame(maxHeight: min(255, max(0, geometry.size.height * 0.5 - 20)))
                                    .padding(10)
                            }
                        }
                }
            }
            HStack {
                Button("Previous page", systemImage: "chevron.left") { show(page - 1) }
                    .labelStyle(.iconOnly)
                    .disabled(page == 0)
                Text("\(page + 1) of \(book.pages.count)")
                    .font(.subheadline.monospacedDigit())
                    .accessibilityIdentifier("reader.position")
                Button("Next page", systemImage: "chevron.right") { show(page + 1) }
                    .labelStyle(.iconOnly)
                    .disabled(page == book.pages.count - 1)
                Button(highlightsEnabled ? "Turn Word Highlights Off" : "Turn Word Highlights On", systemImage: "highlighter") {
                    highlightsEnabled.toggle()
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("reader.highlights")
            }
            .buttonStyle(.glass)
            .disabled(!browser.hasOpenedPage)
            .padding(.vertical, 7)
        }
        .onAppear {
            if let current = browser.page { updatePosition(current.url) }
            if isActive { listenForLookup() }
        }
        .onChange(of: isActive) { _, active in
            if active {
                listenForLookup()
            } else {
                browser.onLookup = nil
                browser.resetReading()
                library.lookup(nil)
            }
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
        .onDisappear {
            browser.onLookup = nil
            if isActive { library.lookup(nil) }
        }
        .task {
            guard !browser.hasOpenedPage else { return }
            do {
                try await browser.preparePublication()
                try Task.checkCancellation()
                show(page)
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

    private func listenForLookup() {
        browser.onLookup = { [weak library] request in library?.lookup(request) }
    }

    private func show(_ index: Int) {
        guard book.pages.indices.contains(index) else { return }
        page = index
        browser.openPublicationPage(book.pages[index])
    }
}
