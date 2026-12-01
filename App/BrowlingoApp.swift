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
    private let directory: URL
    private let catalog: LocalLibrary
    private let packStore: LanguagePackStore
    private(set) var installedPacks: [InflectionLanguage: InflectionPack] = [:]
    private(set) var packOperation: InflectionLanguage?
    private(set) var checkingPackCatalog = false
    private(set) var catalogLanguages: [InflectionLanguage] = []
    private(set) var storage: LocalLibrary
    private(set) var profiles: [StudyProfile] = []
    private(set) var activeProfile: StudyProfile?
    private(set) var readingPages: [ReadingListEntry] = []
    private(set) var vocabularyRevision = 0
    private(set) var dictionaries: [ProfileDictionary] = []
    private(set) var learning: LearningOverview?
    private(set) var popup: LookupPanel?
    private(set) var importing = false
    private(set) var changingDeck = false
    private(set) var changingProfile = false
    private(set) var updatingDictionaries = false
    var error: String?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var learningRefresh = 0

    init(directory: URL, packStore: LanguagePackStore) {
        self.directory = directory
        self.packStore = packStore
        let catalog = LocalLibrary(directory: directory)
        self.catalog = catalog
        storage = catalog
    }

    var profileControlsDisabled: Bool { changingProfile || importing || changingDeck || updatingDictionaries }

    func start() async {
        await refreshPacks()
        do {
            try await loadProfiles()
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func createProfile(_ name: String) async {
        await changeProfile { try await catalog.createProfile(name) }
    }

    func selectProfile(_ id: String) async {
        guard id != activeProfile?.id else { return }
        await changeProfile { try await catalog.selectProfile(id) }
    }

    func setSearch(_ settings: SearchSettings) async {
        guard settings != activeProfile?.search else { return }
        let storage = storage
        await changeProfile { try await storage.setSearch(settings) }
    }

    func refreshPacks() async {
        installedPacks = await packStore.installed()
    }

    var inflectionChoices: [InflectionLanguage] {
        var choices = Set(InflectionLanguage.initialChoices + catalogLanguages + Array(installedPacks.keys))
        if let active = activeProfile?.inflectionLanguage { choices.insert(active) }
        return choices.sorted { $0.rawValue < $1.rawValue }
    }

    func checkPackCatalog() async {
        guard !checkingPackCatalog, packOperation == nil else { return }
        checkingPackCatalog = true
        defer { checkingPackCatalog = false }
        do { catalogLanguages = try await packStore.catalog().packs.map(\.language) }
        catch { self.error = error.localizedDescription }
    }

    func installPack(_ language: InflectionLanguage) async {
        guard packOperation == nil, !checkingPackCatalog else { return }
        packOperation = language
        defer { packOperation = nil }
        do {
            try await packStore.install(language)
            if activeProfile?.inflectionLanguage == language { lookup(nil) }
            await refreshPacks()
        } catch { self.error = error.localizedDescription }
    }

    func removePack(_ language: InflectionLanguage) async {
        guard packOperation == nil, !checkingPackCatalog else { return }
        packOperation = language
        defer { packOperation = nil }
        do {
            try await packStore.remove(language)
            if activeProfile?.inflectionLanguage == language { lookup(nil) }
            await refreshPacks()
        } catch { self.error = error.localizedDescription }
    }

    func setInflectionLanguage(_ language: InflectionLanguage?) async {
        guard language != activeProfile?.inflectionLanguage else { return }
        lookup(nil)
        let storage = storage
        await changeProfile { try await storage.setInflectionLanguage(language) }
    }

    private func changeProfile(_ update: () async throws -> Void) async {
        guard activeProfile != nil, !profileControlsDisabled else { return }
        changingProfile = true
        defer { changingProfile = false }
        do {
            try await update()
            try await loadProfiles()
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func loadProfiles() async throws {
        let overview = try await catalog.profiles()
        profiles = overview.profiles
        let previous = activeProfile?.id ?? LocalLibrary.defaultLearningProfile
        if previous != overview.active.id {
            lookup(nil)
            storage = overview.active.id == LocalLibrary.defaultLearningProfile
                ? catalog : LocalLibrary(directory: directory, learningProfile: overview.active.id)
            dictionaries = []
            learning = nil
            readingPages = []
        }
        activeProfile = overview.active
    }

    func refresh() async {
        let storage = storage
        do {
            let current = try await storage.profileDictionaries()
            if self.storage === storage { dictionaries = current }
        } catch { self.error = error.localizedDescription }
        await refreshLearning()
        await refreshReadingList()
    }

    func refreshReadingList() async {
        guard activeProfile != nil else { return }
        let storage = storage
        do {
            let pages = try await storage.readingList()
            if self.storage === storage { readingPages = pages }
        } catch {
            if self.storage === storage { self.error = error.localizedDescription }
        }
    }

    func savePage(_ url: URL, title: String, coverage: PageCoverage?, at date: Date, using storage: LocalLibrary) async {
        guard !changingProfile, self.storage === storage else { return }
        do {
            try await storage.savePage(url: url.absoluteString, title: title, coverage: coverage, now: date)
            if self.storage === storage { await refreshReadingList() }
        } catch {
            if self.storage === storage { self.error = error.localizedDescription }
        }
    }

    func removePage(_ entry: ReadingListEntry) async {
        guard activeProfile != nil, !changingProfile else { return }
        let storage = storage
        do {
            try await storage.removePage(entry.id)
            if self.storage === storage { await refreshReadingList() }
        } catch {
            if self.storage === storage { self.error = error.localizedDescription }
        }
    }

    func refreshLearning() async {
        guard activeProfile != nil else { return }
        learningRefresh += 1
        let request = learningRefresh
        let storage = storage
        do {
            let current = try await storage.learningOverview()
            if self.storage === storage, learningRefresh == request {
                learning = current
                vocabularyRevision &+= 1
            }
        } catch {
            if self.storage === storage, learningRefresh == request { self.error = error.localizedDescription }
        }
    }

    func createDeck(_ name: String) async {
        guard !changingDeck, !changingProfile else { return }
        changingDeck = true
        defer { changingDeck = false }
        do {
            try await storage.createLearningDeck(name)
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }

    func selectDeck(_ id: Int64) async {
        guard !changingDeck, !changingProfile, id != learning?.selectedDeckID else { return }
        changingDeck = true
        defer { changingDeck = false }
        do {
            try await storage.selectLearningDeck(id)
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }

    func importDictionary(_ url: URL) async {
        guard activeProfile != nil, !importing, !changingProfile, !updatingDictionaries else { return }
        importing = true
        defer { importing = false }
        do {
            _ = try await storage.importArchive(at: url)
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func setDictionary(_ id: Int64, enabled: Bool) async {
        let storage = storage
        await changeDictionaries { try await storage.setDictionary(id, enabled: enabled) }
    }

    func assignDictionaryLanguage(_ id: Int64, language: InflectionLanguage?) async {
        let storage = storage
        await changeDictionaries { try await storage.assignDictionaryLanguage(id, language: language) }
    }

    func moveDictionary(_ id: Int64, up: Bool) async {
        let storage = storage
        await changeDictionaries { try await storage.moveDictionary(id, up: up) }
    }

    private func changeDictionaries(_ update: () async throws -> Void) async {
        guard !changingProfile, !updatingDictionaries, !importing else { return }
        updatingDictionaries = true
        defer { updatingDictionaries = false }
        do {
            try await update()
            dictionaries = try await storage.profileDictionaries()
        } catch { self.error = error.localizedDescription }
    }

    func lookup(_ request: LookupRequest?) {
        lookupTask?.cancel()
        popup = nil
        guard let request, !changingProfile, activeProfile != nil else { return }
        popup = LookupPanel(request: request)
        let storage = storage
        let pack = activeProfile?.inflectionLanguage.flatMap { installedPacks[$0] }
        lookupTask = Task {
            do {
                let definitions = try await storage.lookup(request.candidates, japanese: request.japanese, pack: pack)
                let savedDecks = try await storage.savedDecks(for: definitions)
                guard !Task.isCancelled else { return }
                popup?.savedDecks = savedDecks
                popup?.definitions = definitions
                if definitions.isEmpty {
                    if dictionaries.isEmpty {
                        popup?.message = "Import a dictionary from the Dictionaries tab."
                    } else if !dictionaries.contains(where: \.enabled) {
                        popup?.message = "Enable a dictionary for this profile in the Dictionaries tab."
                    } else {
                        popup?.message = "No definition found."
                    }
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
        guard !changingProfile, let deckID = learning?.selectedDeckID else { return }
        let storage = storage
        do {
            try await storage.save(definition, to: deckID)
            guard self.storage === storage else { return }
            if popup?.definitions?.contains(definition) == true {
                popup?.savedDecks[definition.id, default: []].insert(deckID)
            }
            await refreshLearning()
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
private struct RootView: View {
    private enum Section { case browser, learning, dictionaries, profile }

    @State private var browser = BrowserController()
    @State private var library: LibraryModel
    @State private var section = Section.browser
    @State private var initialized = false
    @State private var showingImporter = false
    private let testSession: UUID?
    #if DEBUG
    private let inflectionTestFixture: InflectionLanguage?
    #endif

    init() {
        #if DEBUG
        let process = ProcessInfo.processInfo
        let session = process.arguments.contains("--ui-testing")
            ? process.environment["BROWLINGO_TEST_LIBRARY"].flatMap(UUID.init(uuidString:))
            : nil
        inflectionTestFixture = session == nil ? nil : process.environment["BROWLINGO_TEST_LANGUAGE"]
            .flatMap { InflectionLanguage(rawValue: $0) }
        #else
        let session: UUID? = nil
        #endif
        testSession = session
        let directory = URL.applicationSupportDirectory.appending(path: "Browlingo", directoryHint: .isDirectory)
        let location = session.map { URL.temporaryDirectory.appending(path: "Browlingo-UI-\($0.uuidString)") } ?? directory
        let packs: LanguagePackStore
        #if DEBUG
        if session != nil {
            let files = ["catalog.json": "BROWLINGO_TEST_PACK_CATALOG", "ja-v1.json": "BROWLINGO_TEST_PACK_JA",
                         "en-v1.json": "BROWLINGO_TEST_PACK_EN"]
            let assets = files.compactMapValues { process.environment[$0].flatMap { Data(base64Encoded: $0) } }
            packs = LanguagePackStore(directory: location, transport: OfflineFixturePackTransport(assets: assets))
        } else {
            packs = .production
        }
        #else
        packs = .production
        #endif
        _library = State(initialValue: LibraryModel(directory: location, packStore: packs))
    }

    var body: some View {
        TabView(selection: $section) {
            Tab("Browser", systemImage: "safari", value: .browser) {
                BrowserView(browser: browser, library: library, isActive: section == .browser)
            }
            Tab("Learning", systemImage: "bookmark", value: .learning) {
                LearningView(library: library, isActive: section == .learning)
                    .id(library.activeProfile?.id)
            }
            Tab("Dictionaries", systemImage: "books.vertical", value: .dictionaries) {
                NavigationStack {
                    List {
                        if library.importing { ProgressView("Importing dictionary…") }
                        if let profile = library.activeProfile, !library.dictionaries.isEmpty {
                            SwiftUI.Section {
                                ForEach(library.dictionaries) { preference in
                                    ProfileDictionaryRow(preference: preference, library: library)
                                }
                            } header: {
                                Text("Dictionaries for \(profile.name)")
                            } footer: {
                                Text("Enabled dictionaries are searched from highest to lowest priority.")
                            }
                        }
                        #if DEBUG
                        if testSession != nil {
                            Button("Import test dictionary") {
                                let name = switch inflectionTestFixture?.rawValue {
                                case "ja": "TestJapaneseDictionary"
                                case "en": "TestEnglishInflectionDictionary"
                                default: "TestDictionary"
                                }
                                guard let url = Bundle.main.url(forResource: name, withExtension: "zip")
                                else { return }
                                Task { await library.importDictionary(url) }
                            }
                            .disabled(library.importing || library.changingProfile || library.activeProfile == nil)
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
                                .disabled(library.importing || library.changingProfile || library.updatingDictionaries || library.activeProfile == nil)
                        }
                    }
                }
            }
            Tab("Profiles", systemImage: "person.crop.circle", value: .profile) {
                ProfilesView(library: library)
            }
        }
        .onChange(of: section) { _, selection in
            if selection != .browser {
                browser.resetReading()
                browser.invalidatePageHighlightIndex()
            }
        }
        .onChange(of: library.activeProfile?.id) { previous, _ in
            if previous != nil {
                browser.resetReading()
                browser.invalidatePageHighlightIndex()
            }
        }
        .task {
            guard !initialized else { return }
            initialized = true
            browser.onLookup = { [weak library] request in library?.lookup(request) }
            await library.start()
            #if DEBUG
            if testSession != nil {
                let name = switch inflectionTestFixture?.rawValue {
                case "ja": "TestJapanesePage"
                case "en": "TestEnglishInflectionPage"
                default: "TestPage"
                }
                browser.openTestPage(named: name)
            }
            #endif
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
    private enum PageSheet: String, Identifiable {
        case analysis, readingList
        var id: Self { self }
    }

    private struct HighlightRun: Hashable {
        let page: BrowserPage?
        let profile: String?
        let vocabularyRevision: Int
        let enabled: Bool
    }

    private struct HighlightSnapshot {
        let run: HighlightRun
        let viewport: Int
        let marks: [PageHighlightMark]
        let summary: String
    }

    let browser: BrowserController
    let library: LibraryModel
    let isActive: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var address = ""
    @State private var sheet: PageSheet?
    @State private var estimate: PageEstimate?
    @State private var estimateFailure: String?
    @State private var estimatePartial = false
    @State private var savingPage = false
    @State private var highlightsEnabled = false
    @State private var highlights: HighlightSnapshot?
    @FocusState private var editingAddress: Bool

    private var highlightRun: HighlightRun {
        HighlightRun(page: browser.page, profile: library.activeProfile?.id,
                     vocabularyRevision: library.vocabularyRevision,
                     enabled: highlightsEnabled && browser.mode == .reading && isActive &&
                         scenePhase == .active && sheet == nil && !editingAddress && !library.changingProfile)
    }

    private var visibleHighlights: HighlightSnapshot? {
        guard let highlights, highlights.run == highlightRun, highlights.viewport == browser.viewportRevision else { return nil }
        return highlights
    }

    private var saveAddress: URL? { browser.page.flatMap { browser.savedAddress(for: $0) } }

    private var isPageSaved: Bool {
        guard let saveAddress else { return false }
        return library.readingPages.contains { $0.url == saveAddress }
    }

    var body: some View {
        let run = highlightRun
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Address or search", text: $address)
                        .keyboardType(.webSearch)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($editingAddress)
                        .onSubmit(submitAddress)
                        .accessibilityIdentifier("browser.address")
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

                if browser.mode == .reading && highlightsEnabled {
                    PageHighlightLegend(summary: visibleHighlights?.summary ?? "Updating highlights…")
                }

                GeometryReader { geometry in
                    WebContent(view: browser.webView)
                        .overlay {
                            if let highlights = visibleHighlights, !highlights.marks.isEmpty {
                                PageHighlightOverlay(marks: highlights.marks)
                            }
                        }
                        .overlay {
                            if !browser.hasOpenedPage {
                                ContentUnavailableView("Open a website", systemImage: "safari",
                                                       description: Text("Enter an address or search to start reading."))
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(action: browser.toggleMode) {
                        Label(browser.mode.rawValue, systemImage: browser.mode == .reading ? "book.fill" : "safari")
                    }
                    .accessibilityIdentifier("browser.mode")
                    .accessibilityLabel(browser.mode.rawValue)
                    .accessibilityHint("Switch between reading and browsing")

                    Button(isPageSaved ? "Page saved" : "Save page",
                           systemImage: isPageSaved ? "bookmark.fill" : "bookmark") {
                        Task { await saveCurrentPage() }
                    }
                    .accessibilityIdentifier("browser.save-page")
                    .disabled(saveAddress == nil || savingPage || isPageSaved ||
                              library.activeProfile == nil || library.changingProfile)

                    Menu("Page tools", systemImage: "ellipsis.circle") {
                        Button("Page Analysis", systemImage: "chart.bar.xaxis") {
                            estimate = nil
                            estimateFailure = nil
                            estimatePartial = false
                            sheet = .analysis
                        }
                        .disabled(browser.page == nil || library.activeProfile == nil || library.changingProfile)
                        Button("Reading List", systemImage: "books.vertical") { sheet = .readingList }
                            .disabled(library.activeProfile == nil || library.changingProfile)
                        if browser.mode == .reading {
                            Button(highlightsEnabled ? "Turn Word Highlights Off" : "Turn Word Highlights On",
                                   systemImage: "highlighter") { highlightsEnabled.toggle() }
                        }
                    }
                    .accessibilityIdentifier("browser.page-tools")
                }
            }
            .onChange(of: browser.currentURL) { _, url in
                guard !editingAddress, let url else { return }
                if BrowserController.isWebURL(url) { address = url.absoluteString }
                else { address = "" }
            }
        }
        .task(id: run) { await showHighlights(for: run) }
        .onChange(of: run.enabled) { _, enabled in
            if !enabled { browser.invalidatePageHighlightIndex() }
        }
        .onChange(of: library.activeProfile?.id) { _, _ in
            highlightsEnabled = false
            sheet = nil
        }
        .sheet(item: $sheet) { value in
            NavigationStack {
                Group {
                    switch value {
                    case .analysis:
                        PageAnalysisView(estimate: estimate, vocabularyPartial: estimatePartial, failure: estimateFailure)
                            .task { await analyzeCurrentPage() }
                    case .readingList:
                        ReadingListView(pages: library.readingPages, profile: library.activeProfile?.name ?? "",
                                        open: openSavedPage, remove: { entry in
                            Task { await library.removePage(entry) }
                        })
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { sheet = nil }
                            .accessibilityIdentifier("page-tools.done")
                    }
                }
            }
        }
    }

    private func analyzeCurrentPage() async {
        guard let page = browser.page else {
            estimateFailure = PageToolsError.unavailable.localizedDescription
            return
        }
        let storage = library.storage
        do {
            let vocabulary = try await storage.pageVocabulary()
            guard !Task.isCancelled, library.storage === storage else { return }
            let result = try await browser.estimate(page, vocabulary: vocabulary)
            guard !Task.isCancelled, library.storage === storage, sheet == .analysis else { return }
            estimatePartial = vocabulary.partial
            estimate = result
        } catch {
            guard !Task.isCancelled, library.storage === storage, sheet == .analysis else { return }
            estimateFailure = (error as? PageToolsError)?.localizedDescription ?? PageToolsError.unavailable.localizedDescription
        }
    }

    private func saveCurrentPage() async {
        guard !savingPage, !isPageSaved, !library.changingProfile, library.activeProfile != nil,
              let page = browser.page, let url = browser.savedAddress(for: page) else { return }
        savingPage = true
        defer { savingPage = false }
        let savedAt = Date.now
        let storage = library.storage
        var coverage: PageCoverage?
        if let vocabulary = try? await storage.pageVocabulary(), library.storage === storage,
           let result = try? await browser.estimate(page, vocabulary: vocabulary) {
            coverage = result.coverage(vocabularyPartial: vocabulary.partial)
        }
        guard !Task.isCancelled, library.storage === storage, !library.changingProfile else { return }
        await library.savePage(url, title: page.title, coverage: coverage, at: savedAt, using: storage)
    }

    private func openSavedPage(_ entry: ReadingListEntry) {
        do {
            try browser.reopenSavedPage(entry.url)
            sheet = nil
        } catch { library.error = error.localizedDescription }
    }

    private func showHighlights(for run: HighlightRun) async {
        guard !Task.isCancelled else { return }
        highlights = nil
        guard run.enabled, run.profile != nil, let page = run.page else { return }
        let storage = library.storage
        func current() -> Bool {
            !Task.isCancelled && run == highlightRun && library.storage === storage && browser.isCurrent(page)
        }
        func show(_ summary: String, marks: [PageHighlightMark] = []) {
            highlights = HighlightSnapshot(run: run, viewport: browser.viewportRevision, marks: marks, summary: summary)
        }

        do {
            let vocabulary = try await storage.pageVocabulary()
            guard current() else { return }
            var status = try await browser.preparePageHighlights(page, vocabulary: vocabulary)
            var lastViewport: Int?
            var lastWebViewport: Int?
            var nextResample = ContinuousClock.now
            while current() {
                if status.state == "stale" {
                    show("Updating highlights…")
                    try await Task.sleep(for: .milliseconds(200))
                    guard current() else { return }
                    status = try await browser.preparePageHighlights(page, vocabulary: vocabulary)
                    lastViewport = nil
                    continue
                }
                guard status.state == "ok" else { show("Highlights are unavailable on this page."); return }
                let nativeViewport = browser.viewportRevision
                if browser.pageViewportIsMoving {
                    highlights = nil
                    lastViewport = nil
                } else if lastViewport != nativeViewport || lastWebViewport != status.viewportRevision ||
                          ContinuousClock.now >= nextResample {
                    let geometry = try await browser.pageHighlightGeometry(page)
                    guard current() else { return }
                    if geometry.state == "stale" {
                        show("Updating highlights…")
                    } else if nativeViewport == browser.viewportRevision && geometry.generation == status.generation &&
                              !browser.pageViewportIsMoving {
                        if let marks = browser.highlightMarks(geometry) {
                            let limited = geometry.truncated || geometry.limited || vocabulary.partial
                            let count = marks.count
                            let summary = switch count {
                            case 0: "No saved words highlighted here."
                            case 1: "1 highlight visible"
                            default: "\(count) highlights visible"
                            }
                            show(limited ? summary + " Limited sample." : summary, marks: marks)
                        } else {
                            show("Highlights are unavailable in this viewport.")
                        }
                        lastViewport = nativeViewport
                        lastWebViewport = geometry.viewportRevision
                        nextResample = ContinuousClock.now.advanced(by: .seconds(1))
                    }
                }
                try await Task.sleep(for: .milliseconds(200))
                guard current() else { return }
                status = try await browser.pageHighlightStatus(page)
            }
        } catch {
            if current() { show("Highlights are unavailable on this page.") }
        }
    }

    private func submitAddress() {
        editingAddress = false
        let search = library.changingProfile ? nil : library.activeProfile?.search
        browser.open(address, search: search)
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
