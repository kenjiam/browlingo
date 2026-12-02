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
    private(set) var languageSearchCandidates: [LanguageSearchCandidate] = []
    private(set) var translationPreferences = WebTranslationPreferences()
    var suggestedTranslationDownload: TranslationPair?
    let fixtureTranslation: Bool
    private(set) var learning: LearningOverview?
    private(set) var popup: LookupPanel?
    private(set) var importing = false
    private(set) var changingDeck = false
    private(set) var changingProfile = false
    private(set) var updatingDictionaries = false
    var error: String?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var learningRefresh = 0

    init(directory: URL, packStore: LanguagePackStore, fixtureTranslation: Bool = false) {
        self.directory = directory
        self.fixtureTranslation = fixtureTranslation
        self.packStore = packStore
        let catalog = LocalLibrary(directory: directory)
        self.catalog = catalog
        storage = catalog
    }

    var profileControlsDisabled: Bool { changingProfile || importing || changingDeck || updatingDictionaries }

    var browserArchiveFile: URL? {
        guard let id = activeProfile?.id, id == LocalLibrary.defaultLearningProfile || UUID(uuidString: id) != nil else { return nil }
        return directory.appending(path: "Browser-\(id).json")
    }

    var publicationResumeFile: URL? {
        guard let id = activeProfile?.id, PublicationPath.isSafe(id), !id.contains("/") else { return nil }
        return directory.appending(path: "Reader-\(id).plist")
    }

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

    func renameProfile(_ id: String, to name: String) async {
        await changeProfile { try await catalog.renameProfile(id, to: name) }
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

    func addLanguageSearchCandidate(tag: LanguageTag, engine: SearchEngine) async {
        let storage = storage
        await changeProfile { try await storage.addLanguageSearchCandidate(tag: tag, engine: engine) }
    }

    func setLanguageSearchCandidate(_ id: Int64, enabled: Bool) async {
        let storage = storage
        await changeProfile { try await storage.setLanguageSearchCandidate(id, enabled: enabled) }
    }

    func setCandidateResultsLanguage(_ id: Int64, language: SearchLanguage) async {
        let storage = storage
        await changeProfile { try await storage.setCandidateResultsLanguage(id, language: language) }
    }

    func searchSettings(for text: String) -> SearchSettings? {
        guard !changingProfile, let active = activeProfile else { return nil }
        guard languageSearchCandidates.contains(where: { $0.activeSettings != nil }) else { return active.search }
        return LanguageSearchCandidate.settings(for: SearchLanguageDetection.language(for: text),
                                                options: languageSearchCandidates, default: active.search)
    }

    func translationTargets() async -> [LanguageTag] {
        let history = (try? await catalog.dictionaryLanguageHistory()) ?? []
        return await OnDeviceWebTranslator.targetChoices(history: history, fixture: fixtureTranslation)
    }

    func setTranslationPreferences(_ preferences: WebTranslationPreferences) async {
        guard preferences != translationPreferences else { return }
        let storage = storage
        await changeProfile { try await storage.setWebTranslationPreferences(preferences) }
    }

    private func suggestTranslationData(for dictionaryID: Int64, using storage: LocalLibrary) async {
        guard !fixtureTranslation, let dictionary = dictionaries.first(where: { $0.id == dictionaryID }),
              let source = dictionary.termLanguage else { return }
        let configured = translationPreferences.target(for: source, studyLanguages: studyLanguages)
        let choices = await translationTargets()
        let definitions = dictionary.definitionLanguage ?? dictionary.assignedDefinitionLanguage
        let candidates = [configured, definitions].compactMap { $0 } + choices
        for target in candidates.prefix(16) where target != source && choices.contains(target) {
            let pair = TranslationPair(source: source, target: target)
            let status = await pair.status()
            guard self.storage === storage else { return }
            if status == .installed { return }
            if status == .supported {
                suggestedTranslationDownload = pair
                return
            }
        }
    }

    func refreshPacks() async {
        installedPacks = await packStore.installed()
    }

    var sharedPackLanguages: Set<InflectionLanguage> {
        Set(InflectionLanguage.initialChoices + catalogLanguages + Array(installedPacks.keys))
    }

    var inflectionChoices: [InflectionLanguage] {
        var choices = sharedPackLanguages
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
            languageSearchCandidates = []
            translationPreferences = WebTranslationPreferences()
            suggestedTranslationDownload = nil
            learning = nil
            readingPages = []
        }
        activeProfile = overview.active
    }

    func refresh() async {
        let storage = storage
        do {
            let current = try await storage.profileDictionaries()
            let candidates = try await storage.languageSearchCandidates()
            let translation = try await storage.webTranslationPreferences()
            if self.storage === storage {
                dictionaries = current
                languageSearchCandidates = candidates
                translationPreferences = translation
            }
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

    func createDeck(_ name: String, language: LanguageTag) async {
        let storage = storage
        await changeDecks { try await storage.createLearningDeck(name, language: language) }
    }

    func assignDeckLanguage(_ id: Int64, language: LanguageTag) async -> Bool {
        let storage = storage
        return await changeDecks { try await storage.assignDeckLanguage(id, language: language) }
    }

    func selectDeck(_ id: Int64) async {
        guard id != learning?.selectedDeckID else { return }
        let storage = storage
        await changeDecks { try await storage.selectLearningDeck(id) }
    }

    func setDeckLinked(_ id: Int64, linked: Bool) async {
        let storage = storage
        await changeDecks { try await storage.setDeckLinked(id, linked: linked) }
    }

    func deleteDeck(_ id: Int64) async {
        let storage = storage
        await changeDecks { try await storage.deleteLearningDeck(id) }
    }

    @discardableResult
    private func changeDecks(_ operation: () async throws -> Void) async -> Bool {
        guard activeProfile != nil, !profileControlsDisabled else { return false }
        changingDeck = true
        defer { changingDeck = false }
        do {
            try await operation()
            await refreshLearning()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func importDictionary(_ url: URL) async {
        guard activeProfile != nil, !importing, !changingProfile, !updatingDictionaries else { return }
        importing = true
        defer { importing = false }
        do {
            let source = storage
            let imported = try await source.importArchive(at: url)
            await refresh()
            Task { await suggestTranslationData(for: imported.id, using: source) }
        } catch { self.error = error.localizedDescription }
    }

    func setDictionary(_ id: Int64, enabled: Bool) async {
        let storage = storage
        await changeDictionaries { try await storage.setDictionary(id, enabled: enabled) }
    }

    var studyLanguages: [LanguageTag] { ProfileDictionary.studyLanguages(in: dictionaries) }

    func setDictionaryLanguage(_ id: Int64, language: LanguageTag?, definitions: Bool) async {
        let storage = storage
        await changeDictionaries { try await storage.setDictionaryLanguage(id, language: language, definitions: definitions) }
        guard language != nil, self.storage === storage else { return }
        Task { await suggestTranslationData(for: id, using: storage) }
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
                        popup?.message = String(localized: "Add a dictionary in Settings → Import Dictionary…")
                    } else if !dictionaries.contains(where: \.enabled) {
                        popup?.message = String(localized: "Enable a dictionary for this profile in Settings → Dictionary Assignments.")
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

    func save(_ definition: Definition, to deckID: Int64) async {
        guard !changingProfile, !changingDeck, deckID == learning?.selectedDeckID else { return }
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
    private enum Section { case browser, library, learning, settings }

    @State private var browserSession = BrowserSession()
    @State private var library: LibraryModel
    @State private var section = Section.browser
    @State private var initialized = false
    @State private var showingImporter = false
    private let testSession: UUID?
    #if DEBUG
    private let inflectionTestFixture: InflectionLanguage?
    private let restoreBrowserFixture: Bool
    private let wordIndexFixture: Bool
    #endif

    init() {
        #if DEBUG
        let process = ProcessInfo.processInfo
        let session = process.arguments.contains("--ui-testing")
            ? process.environment["BROWLINGO_TEST_LIBRARY"].flatMap(UUID.init(uuidString:))
            : nil
        inflectionTestFixture = session == nil ? nil : process.environment["BROWLINGO_TEST_LANGUAGE"]
            .flatMap { InflectionLanguage(rawValue: $0) }
        restoreBrowserFixture = session != nil && process.environment["BROWLINGO_TEST_RESTORE_BROWSER"] == "1"
        wordIndexFixture = session != nil && process.environment["BROWLINGO_TEST_WORD_INDEX"] == "1"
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
        #if DEBUG
        let translateFixture = session != nil && ProcessInfo.processInfo.environment["BROWLINGO_TEST_TRANSLATE"] == "1"
        #else
        let translateFixture = false
        #endif
        _library = State(initialValue: LibraryModel(directory: location, packStore: packs, fixtureTranslation: translateFixture))
    }

    var body: some View {
        TabView(selection: $section) {
            Tab("Browser", systemImage: "safari", value: .browser) {
                if let browser = browserSession.browser {
                    BrowserView(browser: browser, session: browserSession, library: library, isActive: section == .browser)
                        .id(browserSession.selectedID)
                } else {
                    ProgressView("Opening browser…")
                }
            }
            Tab("Library", systemImage: "book", value: .library) {
                MediaReadersView(library: library, isActive: section == .library, testFixtures: testSession != nil)
            }
            Tab("Learning", systemImage: "bookmark", value: .learning) {
                #if DEBUG
                LearningView(library: library, isActive: section == .learning, testIndexRows: wordIndexFixture)
                    .id(library.activeProfile?.id)
                #else
                LearningView(library: library, isActive: section == .learning)
                    .id(library.activeProfile?.id)
                #endif
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                NavigationStack {
                    SettingsView(library: library, dictionaries: installedDictionarySettings) {
                        showingImporter = true
                    }
                }
            }
        }
        .onChange(of: section) { _, selection in
            library.lookup(nil)
            if selection != .browser {
                browserSession.browser?.resetReading()
                browserSession.browser?.invalidatePageHighlightIndex()
            }
        }
        .onChange(of: library.activeProfile?.id) { _, _ in configureBrowser() }
        .task {
            guard !initialized else { return }
            initialized = true
            let activeSection = $section
            browserSession.onLookup = { [weak library] request in
                if activeSection.wrappedValue == .browser { library?.lookup(request) }
            }
            await library.start()
            configureBrowser()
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
    private var installedDictionarySettings: some View {
        List {
            if library.importing { ProgressView("Importing dictionary…") }
            if !library.dictionaries.isEmpty {
                SwiftUI.Section {
                    // Every installed dictionary already has an assignment row for every profile.
                    // Device inventory uses import order, independently of that profile's lookup order.
                    ForEach(library.dictionaries.map(\.dictionary).sorted { $0.id < $1.id }) { dictionary in
                        DictionaryInfoLabel(dictionary: dictionary)
                    }
                } footer: {
                    Text("Dictionary files are shared on this device. A new import is enabled for the current profile.")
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
                    let fixture = wordIndexFixture ? "TestStudyIndexDictionary" : name
                    guard let url = Bundle.main.url(forResource: fixture, withExtension: "zip") else { return }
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
        .navigationTitle("Installed Dictionaries")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Import Dictionary…", systemImage: "square.and.arrow.down") { showingImporter = true }
                    .disabled(library.importing || library.changingProfile || library.updatingDictionaries || library.activeProfile == nil)
            }
        }
    }

    private func configureBrowser() {
        guard let id = library.activeProfile?.id, let file = library.browserArchiveFile else { return }
        #if DEBUG
        let name = switch inflectionTestFixture?.rawValue {
        case "ja": "TestJapanesePage"
        case "en": "TestEnglishInflectionPage"
        default: "TestPage"
        }
        let fixture = testSession == nil ? nil :
            (library.fixtureTranslation ? "TestTranslationPage" : (wordIndexFixture ? "TestStudyIndexPage" : name))
        browserSession.configure(profile: id, file: file, testFixture: fixture, restoreFixture: restoreBrowserFixture)
        #else
        browserSession.configure(profile: id, file: file, testFixture: nil, restoreFixture: false)
        #endif
    }
}

@MainActor
private struct BrowserView: View {
    private enum PageSheet: String, Identifiable {
        case analysis, readingList, tabs, bookmarks, history, lookup, translation
        var id: Self { self }
    }

    let browser: BrowserController
    let session: BrowserSession
    let library: LibraryModel
    let isActive: Bool
    @State private var lookupInput = ""
    @State private var address = ""
    @State private var sheet: PageSheet?
    @State private var estimate: PageEstimate?
    @State private var estimateFailure: String?
    @State private var estimatePartial = false
    @State private var savingPage = false
    @State private var translation = BrowserTranslation()
    @State private var translationScope = WebTranslationScope.page
    @State private var highlightsEnabled = false
    @FocusState private var editingAddress: Bool
    @FocusState private var editingLookup: Bool

    private var saveAddress: URL? { browser.page.flatMap { browser.savedAddress(for: $0) } }

    private var isPageSaved: Bool {
        guard let saveAddress else { return false }
        return library.readingPages.contains { $0.url == saveAddress }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                browserBar
                translationNotice

                if let error = browser.error ?? session.error {
                    HStack {
                        Text(error).font(.footnote)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") {
                            browser.clearError()
                            session.error = nil
                        }
                        .labelStyle(.iconOnly)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial)
                }

                PageWordHighlights(browser: browser, library: library,
                                   enabled: browser.mode == .reading && highlightsEnabled && !browser.isProtectedVideoPage,
                                   isActive: isActive && sheet == nil && !editingAddress) { marks in
                    GeometryReader { geometry in
                        WebContent(view: browser.webView)
                            .overlay {
                                if !marks.isEmpty {
                                    PageHighlightOverlay(marks: marks)
                                }
                            }
                            .overlay {
                                if !browser.hasOpenedPage {
                                    ContentUnavailableView("Open a website", systemImage: "safari",
                                                           description: Text("Enter an address or search to start reading."))
                                }
                            }
                            .overlay(alignment: library.popup?.request.upperHalf == false ? .top : .bottom) {
                                if isActive, !browser.isProtectedVideoPage, sheet == nil, let popup = library.popup {
                                    DictionaryPopupView(popup: popup, library: library, close: browser.resetReading)
                                        .frame(maxHeight: min(255, max(0, geometry.size.height * 0.5 - 20)))
                                        .padding(10)
                                }
                            }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear(perform: updateAddress)
            .onChange(of: browser.currentURL) { _, _ in updateAddress() }
        }
        .onChange(of: library.activeProfile?.id) { _, _ in
            highlightsEnabled = false
            sheet = nil
        }
        .task(id: translationContext) {
            await translation.synchronize(translationContext, in: browser, library: library)
        }
        .sheet(item: $sheet, onDismiss: { browser.resetReading() }) { value in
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
                    case .tabs:
                        BrowserTabsView(session: session) { sheet = nil }
                    case .bookmarks:
                        BrowserEntriesView(title: "Bookmarks", entries: session.archive.bookmarks,
                                           open: openBrowserEntry, remove: session.toggleBookmark)
                    case .history:
                        BrowserEntriesView(title: "History", entries: session.archive.history,
                                           open: openBrowserEntry, clear: session.clearHistory)
                    case .translation:
                        WebTranslationTargetView(scope: translationScope, library: library) { target in
                            let scope = translationScope
                            sheet = nil
                            Task { await translation.start(scope, target: target, in: browser, library: library) }
                        }
                    case .lookup:
                        Form {
                            TextField("Word", text: $lookupInput)
                                .focused($editingLookup)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                                .onSubmit(lookUpTypedWord)
                                .accessibilityIdentifier("browser.lookup-input")
                            Button("Look Up", action: lookUpTypedWord)
                                .disabled(lookupInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if let popup = library.popup {
                                DictionaryPopupView(popup: popup, library: library, close: { library.lookup(nil) })
                                    .frame(maxHeight: 240)
                            }
                        }
                        .navigationTitle("Look Up Word")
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

    private var translationContext: BrowserTranslation.Context {
        BrowserTranslation.Context(profile: library.activeProfile?.id, page: browser.page?.revision, url: browser.page?.url,
                                   reading: isActive && browser.mode == .reading && !browser.isProtectedVideoPage,
                                   preferences: library.translationPreferences)
    }

    @ViewBuilder
    private var translationNotice: some View {
        if let status = translation.status {
            Group {
                switch status {
                case .translating:
                    ProgressView("Translating on this device…").font(.footnote)
                case .download(let pair):
                    TranslationPreparationView(pair: pair) {
                        Task { await translation.retry(in: browser, library: library) }
                    }
                    .id(pair)
                case .translated(let count, let partial):
                    Text(translationStatusLabel(count: count, partial: partial))
                        .font(.footnote)
                        .accessibilityIdentifier("translation.status")
                case .message(let message):
                    Text(verbatim: message).font(.footnote).accessibilityIdentifier("translation.message")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
    }

    private func translationStatusLabel(count: Int, partial: Bool) -> LocalizedStringKey {
        if partial { return "Translated \(count) text sections. Some content was skipped." }
        if count == 1 { return "Translated one text section on this device." }
        return "Translated \(count) text sections on this device."
    }

    private var translationMenu: some View {
        Menu("Translation", systemImage: "translate") {
            Button("Translate Selection", systemImage: "text.viewfinder") {
                translationScope = .selection
                sheet = .translation
            }
            .disabled(browser.page == nil)
            Button("Translate Page", systemImage: "translate") {
                translationScope = .page
                sheet = .translation
            }
            .disabled(browser.page == nil)
            if translation.hasTranslation {
                Button("Original and Translation") {
                    Task { await browser.setTranslationStyle(.parallel) }
                }
                Button("Translation Only") {
                    Task { await browser.setTranslationStyle(.translationOnly) }
                }
                Button("Restore Original", systemImage: "arrow.uturn.backward") { translation.reset(in: browser) }
            }
        }
        .menuOrder(.fixed)
    }

    private var browserBar: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 8) {
                navigationControls
                addressControls
                browserMenu
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var navigationControls: some View {
        HStack(spacing: 0) {
            Button(action: browser.goBack) {
                Image(systemName: "chevron.left")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Back")
            .disabled(!browser.canGoBack)
            Button(action: browser.goForward) {
                Image(systemName: "chevron.right")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Forward")
            .disabled(!browser.canGoForward)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var addressControls: some View {
        HStack(spacing: 4) {
            if session.isPrivate {
                Image(systemName: "lock.shield.fill").accessibilityLabel("Private tab")
            }
            TextField("Address or search", text: $address,
                      prompt: Text("Address or search").foregroundStyle(Color.primary))
                .keyboardType(.webSearch)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($editingAddress)
                .onSubmit(submitAddress)
                .accessibilityIdentifier("browser.address")
                .accessibilityAction(named: Text("Manage tabs")) { openTabs() }
            Button(action: browser.reloadOrStop) {
                Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(browser.isLoading ? "Stop loading" : "Reload")
            .disabled(!browser.hasOpenedPage)
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
            let translation = drag.translation
            if !editingAddress, translation.height > 38, translation.height > abs(translation.width) * 1.35 {
                openTabs()
            }
        })
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var browserMenu: some View {
        Menu {
            Button("Tabs", systemImage: "square.on.square", action: openTabs)
                .accessibilityIdentifier("browser.tabs-command")
            Button("Bookmarks", systemImage: "bookmarks") { sheet = .bookmarks }
                .disabled(session.isPrivate)
            Button("History", systemImage: "clock.arrow.circlepath") { sheet = .history }
                .disabled(session.isPrivate)
            if let entry = currentEntry {
                let added = session.archive.bookmarks.contains { $0.url == entry.url }
                Button(added ? "Remove Bookmark" : "Add Bookmark", systemImage: "bookmark") {
                    session.toggleBookmark(entry)
                }
                .disabled(session.isPrivate)
            }
            Button(isPageSaved ? "Page saved" : "Add to Reading List", systemImage: "text.badge.plus") {
                Task { await saveCurrentPage() }
            }
            .accessibilityIdentifier("browser.save-page")
            .disabled(session.isPrivate || saveAddress == nil || savingPage || isPageSaved ||
                      library.activeProfile == nil || library.changingProfile)
            Button("Reading List", systemImage: "books.vertical") { sheet = .readingList }
                .disabled(session.isPrivate || library.activeProfile == nil || library.changingProfile)

            if browser.mode == .reading, !browser.isProtectedVideoPage {
                translationMenu
            }

            Section("Reading") {
                Button(browser.mode.rawValue, systemImage: browser.mode == .reading ? "book.fill" : "safari",
                       action: browser.toggleMode)
                    .accessibilityIdentifier("browser.mode")
                    .accessibilityHint("Switch between reading and browsing")
                    .disabled(browser.isProtectedVideoPage)
                Button("Page Analysis", systemImage: "chart.bar.xaxis") {
                    estimate = nil
                    estimateFailure = nil
                    estimatePartial = false
                    sheet = .analysis
                }
                .disabled(browser.isProtectedVideoPage || browser.page == nil ||
                          library.activeProfile == nil || library.changingProfile)
                if browser.mode == .reading && !browser.isProtectedVideoPage {
                    Button(highlightsEnabled ? "Turn Word Highlights Off" : "Turn Word Highlights On",
                           systemImage: "highlighter") { highlightsEnabled.toggle() }
                }
                Button("Look Up Word", systemImage: "text.magnifyingglass") {
                    lookupInput = ""
                    browser.resetReading()
                    sheet = .lookup
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel("Page tools")
        .accessibilityValue(browser.isProtectedVideoPage ? BrowserMode.browsing.rawValue : browser.mode.rawValue)
        .accessibilityIdentifier("browser.page-tools")
    }

    private var currentEntry: BrowserEntry? {
        guard let page = browser.page, let url = browser.savedAddress(for: page) else { return nil }
        return BrowserEntry(url: url, title: page.title)
    }

    private func updateAddress() {
        guard !editingAddress else { return }
        if let url = browser.currentURL, BrowserController.isWebURL(url) { address = url.absoluteString }
        else { address = "" }
    }

    private func openTabs() {
        editingAddress = false
        browser.resetReading()
        sheet = .tabs
    }

    private func openBrowserEntry(_ entry: BrowserEntry) {
        do {
            try browser.reopenSavedPage(entry.url)
            sheet = nil
        } catch { library.error = error.localizedDescription }
    }

    private func lookUpTypedWord() {
        let word = lookupInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, word.utf8.count <= 512 else { return }
        editingLookup = false
        let japanese = MediaLexicon.japaneseContext(in: word, utf16Offset: 0)
        library.lookup(LookupRequest(candidates: [word], upperHalf: true, japanese: japanese))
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
        guard !session.isPrivate, !savingPage, !isPageSaved, !library.changingProfile, library.activeProfile != nil,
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

    private func submitAddress() {
        editingAddress = false
        browser.open(address, searchFor: library.searchSettings(for:))
    }
}

@MainActor
struct DictionaryPopupView: View {
    private struct PendingSave: Identifiable {
        let definition: Definition
        let deck: LearningDeck
        var id: Int64 { definition.id }
    }

    let popup: LookupPanel
    let library: LibraryModel
    let close: () -> Void
    @State private var pendingSave: PendingSave?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(popup.definitions?.first?.term ?? popup.request.candidates[0])
                    .font(.headline)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: close) {
                    Label("Close definition", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("lookup.close")
            }
            if let message = popup.message {
                Text(message).font(.subheadline)
            } else if let definitions = popup.definitions {
                if let learning = library.learning, !learning.decks.isEmpty {
                    let deck = learning.selectedDeck
                    Menu {
                        ForEach(learning.decks) { destination in
                            Button {
                                Task { await library.selectDeck(destination.id) }
                            } label: {
                                let name = destination.language.map { "\(destination.name) · \($0.title)" } ?? destination.name
                                if destination.id == deck?.id {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: name)
                                }
                            }
                        }
                    } label: {
                        if let deck {
                            Label("Save to \(deck.name)", systemImage: "tray")
                                .font(.subheadline)
                                .lineLimit(1)
                        } else {
                            Label("Choose Save Deck", systemImage: "tray")
                                .font(.subheadline)
                        }
                    }
                    .accessibilityLabel(deck.map { String(localized: "Save to \($0.name)") }
                                        ?? String(localized: "Choose Save Deck"))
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
                                    saveWord(definition)
                                } label: {
                                    Label(library.isSaved(definition) ? "Saved" : "Save word",
                                          systemImage: library.isSaved(definition) ? "checkmark" : "bookmark")
                                    .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.glass)
                                .disabled(library.learning?.selectedDeck == nil || library.changingDeck || library.isSaved(definition))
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
        .sheet(item: $pendingSave) { item in
            DeckLanguageEditor(library: library, deck: item.deck) { language in
                if await library.assignDeckLanguage(item.deck.id, language: language) {
                    await library.save(item.definition, to: item.deck.id)
                }
            }
        }
    }

    private func saveWord(_ definition: Definition) {
        guard let deck = library.learning?.selectedDeck else { return }
        if deck.language == nil {
            pendingSave = PendingSave(definition: definition, deck: deck)
        } else {
            Task { await library.save(definition, to: deck.id) }
        }
    }
}

@MainActor
struct WebContent: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
