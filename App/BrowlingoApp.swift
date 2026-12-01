import Observation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@main
@MainActor
struct BrowlingoApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct LookupPanel {
    let request: LookupRequest
    var definitions: [Definition]?
    var message: String?
    var savedDecks: [Int64: Set<Int64>] = [:]
}

@MainActor
@Observable
final class LibraryModel {
    let storage: LocalLibrary
    private(set) var dictionaries: [DictionaryInfo] = []
    private(set) var learning: LearningOverview?
    private(set) var popup: LookupPanel?
    private(set) var importing = false
    private(set) var changingDeck = false
    var error: String?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var learningRefresh = 0

    init(directory: URL) {
        storage = LocalLibrary(directory: directory)
    }

    func refresh() async {
        do {
            dictionaries = try await storage.dictionaries()
        } catch { self.error = error.localizedDescription }
        await refreshLearning()
    }

    func refreshLearning() async {
        learningRefresh += 1
        let request = learningRefresh
        do {
            let current = try await storage.learningOverview()
            if learningRefresh == request { learning = current }
        } catch {
            if learningRefresh == request { self.error = error.localizedDescription }
        }
    }

    func createDeck(_ name: String) async {
        guard !changingDeck else { return }
        changingDeck = true
        defer { changingDeck = false }
        do {
            try await storage.createLearningDeck(name)
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }

    func selectDeck(_ id: Int64) async {
        guard !changingDeck, id != learning?.selectedDeckID else { return }
        changingDeck = true
        defer { changingDeck = false }
        do {
            try await storage.selectLearningDeck(id)
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }

    func importDictionary(_ url: URL) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        do {
            _ = try await storage.importArchive(at: url)
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func lookup(_ request: LookupRequest?) {
        lookupTask?.cancel()
        popup = nil
        guard let request else { return }
        popup = LookupPanel(request: request)
        lookupTask = Task {
            do {
                let definitions = try await storage.lookup(request.candidates)
                let savedDecks = try await storage.savedDecks(for: definitions)
                guard !Task.isCancelled else { return }
                popup?.savedDecks = savedDecks
                popup?.definitions = definitions
                if definitions.isEmpty {
                    popup?.message = dictionaries.isEmpty
                        ? "Import a dictionary from the Dictionaries tab."
                        : "No definition found."
                }
            } catch {
                guard !Task.isCancelled else { return }
                popup?.message = error.localizedDescription
            }
        }
    }

    func isSaved(_ definition: Definition) -> Bool {
        guard let deckID = learning?.selectedDeckID else { return false }
        return popup?.savedDecks[definition.id]?.contains(deckID) == true
    }

    func save(_ definition: Definition) async {
        guard let deckID = learning?.selectedDeckID else { return }
        do {
            try await storage.save(definition, to: deckID)
            if popup?.definitions?.contains(definition) == true {
                popup?.savedDecks[definition.id, default: []].insert(deckID)
            }
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
private struct RootView: View {
    private enum Section { case browser, learning, dictionaries }

    @State private var browser = BrowserController()
    @State private var library: LibraryModel
    @State private var section = Section.browser
    @State private var initialized = false
    @State private var showingImporter = false
    private let testSession: UUID?

    init() {
        #if DEBUG
        let process = ProcessInfo.processInfo
        let session = process.arguments.contains("--ui-testing")
            ? process.environment["BROWLINGO_TEST_LIBRARY"].flatMap(UUID.init(uuidString:))
            : nil
        #else
        let session: UUID? = nil
        #endif
        testSession = session
        let directory = URL.applicationSupportDirectory.appending(path: "Browlingo", directoryHint: .isDirectory)
        let location = session.map { URL.temporaryDirectory.appending(path: "Browlingo-UI-\($0.uuidString)") } ?? directory
        _library = State(initialValue: LibraryModel(directory: location))
    }

    var body: some View {
        TabView(selection: $section) {
            Tab("Browser", systemImage: "safari", value: .browser) {
                BrowserView(browser: browser, library: library)
            }
            Tab("Learning", systemImage: "bookmark", value: .learning) {
                LearningView(library: library, isActive: section == .learning)
            }
            Tab("Dictionaries", systemImage: "books.vertical", value: .dictionaries) {
                NavigationStack {
                    List {
                        if library.importing { ProgressView("Importing dictionary…") }
                        ForEach(library.dictionaries) { dictionary in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(dictionary.title).font(.headline)
                                Text("\(dictionary.count) entries · \(dictionary.revision)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        #if DEBUG
                        if testSession != nil {
                            Button("Import test dictionary") {
                                guard let url = Bundle.main.url(forResource: "TestDictionary", withExtension: "zip")
                                else { return }
                                Task { await library.importDictionary(url) }
                            }
                            .disabled(library.importing)
                        }
                        #endif
                    }
                    .overlay {
                        if library.dictionaries.isEmpty && !library.importing && testSession == nil {
                            ContentUnavailableView("No dictionaries", systemImage: "books.vertical",
                                                   description: Text("Import a Yomitan format 3 dictionary ZIP."))
                        }
                    }
                    .navigationTitle("Dictionaries")
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Import ZIP", systemImage: "square.and.arrow.down") { showingImporter = true }
                                .disabled(library.importing)
                        }
                    }
                }
            }
        }
        .onChange(of: section) { _, selection in
            if selection != .browser { browser.resetReading() }
        }
        .task {
            guard !initialized else { return }
            initialized = true
            browser.onLookup = { [weak library] request in library?.lookup(request) }
            #if DEBUG
            if testSession != nil { browser.openTestPage() }
            #endif
            await library.refresh()
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): Task { await library.importDictionary(url) }
            case .failure(let error): library.error = error.localizedDescription
            }
        }
        .alert("Local library", isPresented: Binding(
            get: { library.error != nil }, set: { if !$0 { library.error = nil } }
        )) {
            Button("OK", role: .cancel) { library.error = nil }
        } message: {
            Text(library.error ?? "")
        }
    }
}

@MainActor
private struct BrowserView: View {
    let browser: BrowserController
    let library: LibraryModel
    @State private var address = ""
    @FocusState private var editingAddress: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Website address", text: $address)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($editingAddress)
                        .onSubmit(submitAddress)
                        .padding(.leading, 14)
                    Button(action: browser.reloadOrStop) {
                        Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(browser.isLoading ? "Stop loading" : "Reload")
                    .disabled(!browser.hasOpenedPage)
                }
                .glassEffect()
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                if let error = browser.error {
                    HStack {
                        Text(error).font(.footnote)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark", action: browser.clearError).labelStyle(.iconOnly)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial)
                }

                GeometryReader { geometry in
                    WebContent(view: browser.webView)
                        .overlay {
                            if !browser.hasOpenedPage {
                                ContentUnavailableView("Open a website", systemImage: "safari",
                                                       description: Text("Enter a URL to start reading."))
                            }
                        }
                        .overlay(alignment: library.popup?.request.upperHalf == false ? .top : .bottom) {
                            if let popup = library.popup {
                                lookupCard(popup)
                                    .frame(maxHeight: min(255, max(0, geometry.size.height * 0.5 - 20)))
                                    .padding(10)
                            }
                        }
                }
            }
            .navigationTitle("Browlingo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.left", action: browser.goBack).disabled(!browser.canGoBack)
                    Button("Forward", systemImage: "chevron.right", action: browser.goForward).disabled(!browser.canGoForward)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: browser.toggleMode) {
                        Label(browser.mode.rawValue, systemImage: browser.mode == .reading ? "book.fill" : "safari")
                    }
                    .accessibilityIdentifier("browser.mode")
                    .accessibilityLabel(browser.mode.rawValue)
                    .accessibilityHint("Switch between reading and browsing")
                }
            }
            .onChange(of: browser.currentURL) { _, url in
                guard !editingAddress, let url else { return }
                if BrowserController.isWebURL(url) { address = url.absoluteString }
                else { address = "" }
            }
        }
    }

    private func submitAddress() {
        editingAddress = false
        browser.open(address)
    }

    private func lookupCard(_ popup: LookupPanel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(popup.definitions?.first?.term ?? popup.request.candidates[0])
                    .font(.headline)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close definition", systemImage: "xmark", action: browser.resetReading)
                    .labelStyle(.iconOnly)
            }
            if let message = popup.message {
                Text(message).font(.subheadline)
            } else if let definitions = popup.definitions {
                if let learning = library.learning, let deck = learning.selectedDeck {
                    Menu {
                        ForEach(learning.decks) { destination in
                            Button {
                                Task { await library.selectDeck(destination.id) }
                            } label: {
                                if destination.id == deck.id {
                                    Label(destination.name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: destination.name)
                                }
                            }
                        }
                    } label: {
                        Label("Save to \(deck.name)", systemImage: "tray")
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                    .accessibilityLabel("Save to \(deck.name)")
                    .accessibilityIdentifier("lookup.save-deck")
                    .disabled(library.changingDeck)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(definitions) { definition in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    if !definition.reading.isEmpty {
                                        Text(definition.reading).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: definition.text)
                                    Text(verbatim: definition.dictionary).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    Task { await library.save(definition) }
                                } label: {
                                    Label(library.isSaved(definition) ? "Saved" : "Save word",
                                          systemImage: library.isSaved(definition) ? "checkmark" : "bookmark")
                                    .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.glass)
                                .disabled(library.learning == nil || library.changingDeck || library.isSaved(definition))
                            }
                        }
                    }
                }
            } else {
                ProgressView("Looking up…")
            }
        }
        .padding(14)
        .frame(maxWidth: 520, alignment: .leading)
        .glassEffect(in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictionary lookup")
        .accessibilityIdentifier("lookup.card")
    }
}

@MainActor
private struct WebContent: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
