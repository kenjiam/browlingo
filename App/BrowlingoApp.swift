import Combine
import Observation
import QuartzCore
import SwiftUI
import UIKit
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
    let id = UUID()
    let request: LookupRequest
    var definitions: [Definition]?
    var progress: DictionaryLookupProgress?
    var selection: DictionarySelection?
    var message: String?
    var setup: DictionaryLookupSetup?
    var inflectionIndexReady: Bool?
    var savedDecks: [Int64: Set<Int64>] = [:]
    var hasMoreDefinitions = false
    var isLoadingMore = false
}

enum InflectedLookupStatus {
    case exactOnly, installedNotSelected, missing(InflectionLanguage), noDictionary(InflectionLanguage)
    case preparing(InflectionLanguage), unavailable(InflectionLanguage), ready(InflectionLanguage)

    var label: LocalizedStringKey? {
        switch self {
        case .exactOnly: nil
        case .installedNotSelected: "This profile uses exact matches only. To use installed rules, choose a language under Settings → Inflected lookup."
        case .missing(let language): "\(language.title) rules are missing. Exact lookup is available."
        case .noDictionary(let language): "This profile has no enabled \(language.title) dictionary."
        case .preparing(let language): "Preparing \(language.title) inflected lookup. Exact lookup is available."
        case .unavailable(let language): "\(language.title) inflected lookup is unavailable. Exact lookup is available. You can prepare the index again in Settings."
        case .ready(let language): "\(language.title) inflected lookup is ready."
        }
    }
}

@MainActor
@Observable
final class LibraryModel {
    private enum IndexState {
        case preparing, unavailable(LanguagePackRelease), ready(LanguagePackRelease)
    }

    private let directory: URL
    private let catalog: LocalLibrary
    private let packStore: LanguagePackStore
    private(set) var installedPacks: [InflectionLanguage: InstalledLanguageRules] = [:]
    private var inflectionIndexState = IndexState.preparing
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
    private var lookupHistory: [LookupPanel] = []
    var canGoBackInLookup: Bool { !lookupHistory.isEmpty }
    private(set) var importing = false
    private(set) var changingDeck = false
    private(set) var changingProfile = false
    private(set) var updatingDictionaries = false
    var error: String?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var dictionaryIndexTask: Task<Void, Never>?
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
        let language = activeProfile?.inflectionLanguage
        let before = language.flatMap { installedPacks[$0]?.release }
        installedPacks = await packStore.installed()
        if before != language.flatMap({ installedPacks[$0]?.release }) {
            lookup(nil)
            prepareDictionaryIndex()
        }
    }

    var sharedPackLanguages: Set<InflectionLanguage> {
        Set(LanguagePackRelease.supportedCodes.compactMap(InflectionLanguage.init(rawValue:)) +
            catalogLanguages + Array(installedPacks.keys))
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

    func supportsInflection(_ language: InflectionLanguage) -> Bool {
        installedPacks[language] != nil
    }

    var inflectedLookupStatus: InflectedLookupStatus {
        guard let language = activeProfile?.inflectionLanguage else {
            return installedPacks.isEmpty ? .exactOnly : .installedNotSelected
        }
        guard let pack = installedPacks[language] else { return .missing(language) }
        guard dictionaries.contains(where: { $0.enabled && $0.termLanguage?.primary == language.rawValue }) else {
            return .noDictionary(language)
        }
        switch inflectionIndexState {
        case .unavailable(let release) where release == pack.release: return .unavailable(language)
        case .ready(let release) where release == pack.release: return .ready(language)
        default: return .preparing(language)
        }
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
                prepareDictionaryIndex()
            }
        } catch { self.error = error.localizedDescription }
        await refreshLearning()
        await refreshReadingList()
    }

    private func prepareDictionaryIndex() {
        dictionaryIndexTask?.cancel()
        inflectionIndexState = .preparing
        guard !dictionaries.isEmpty else { return }
        // The cache is shared by profiles. Yield between commits so reading and imports can proceed.
        let catalog = catalog
        let pack = activeProfile?.inflectionLanguage.flatMap { installedPacks[$0] }
        var indexes: [IndependentDictionary] = [.exact]
        if let pack { indexes.append(IndependentDictionary(pack: pack)) }
        dictionaryIndexTask = Task(priority: .utility) {
            do {
                for index in indexes {
                    while !Task.isCancelled, try await catalog.prepareDictionaryIndexBatch(using: index) {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                }
                if !Task.isCancelled, let pack { inflectionIndexState = .ready(pack.release) }
            } catch {
                if !Task.isCancelled, let pack { inflectionIndexState = .unavailable(pack.release) }
            }
        }
    }

    func retryInflectionIndex() {
        guard case .unavailable = inflectedLookupStatus else { return }
        prepareDictionaryIndex()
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

    func importStudyText(_ preview: StudyTextImport.Preview, to deckID: Int64) async throws -> Int {
        guard activeProfile != nil, !profileControlsDisabled else { throw LearningError.unavailableDeck }
        changingDeck = true
        defer { changingDeck = false }
        let count = try await storage.importStudyText(preview, to: deckID)
        await refreshLearning()
        return count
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
        let lookupID = popup?.id
        do {
            let source = storage
            let imported = try await source.importArchive(at: url)
            await refresh()
            if popup?.id == lookupID { lookup(nil) }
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
        lookup(nil)
        defer { updatingDictionaries = false }
        do {
            try await update()
            dictionaries = try await storage.profileDictionaries()
        } catch { self.error = error.localizedDescription }
    }

    func lookup(_ request: LookupRequest?) {
        lookupHistory.removeAll()
        showLookup(request)
    }

    func lookUpDefinitionWord(in text: String, at offset: Int) {
        guard var parent = popup, parent.definitions != nil, !changingProfile else { return }
        let input = DictionaryInput.tap(in: text, at: offset, kind: .definition,
                                        documentID: parent.id.uuidString, unitID: "glossary")
        let latin = LatinTapContext(text: text, offset: offset).candidates()
        let request: LookupRequest
        if !latin.isEmpty {
            request = LookupRequest(candidates: latin, upperHalf: parent.request.upperHalf, japanese: nil,
                                    anchor: parent.request.anchor, sourceWord: latin.last, dictionaryInput: input)
        } else {
            let words = MediaLexicon.words(in: text, limit: 12_000)
            guard let index = words.firstIndex(where: { NSLocationInRange(offset, NSRange($0.range, in: text)) }) else { return }
            let selected = MediaLexicon.lookupRequest(in: text, words: words, at: index)
            request = LookupRequest(candidates: selected.candidates, upperHalf: parent.request.upperHalf,
                                    japanese: selected.japanese, anchor: parent.request.anchor,
                                    sourceWord: words[index].term, dictionaryInput: input)
        }
        if request.candidates == parent.request.candidates,
           input?.source.original == parent.request.dictionaryInput?.source.original,
           input?.entryPoint == parent.request.dictionaryInput?.entryPoint { return }
        if lookupHistory.count == 12 { lookupHistory.removeFirst() }
        parent.isLoadingMore = false
        lookupHistory.append(parent)
        showLookup(request)
    }

    func goBackInLookup() {
        guard let previous = lookupHistory.popLast() else { return }
        lookupTask?.cancel()
        popup = previous
    }

    private func showLookup(_ request: LookupRequest?) {
        lookupTask?.cancel()
        guard let request, !changingProfile, !updatingDictionaries, activeProfile != nil else {
            popup = nil
            return
        }
        let pending = LookupPanel(request: request)
        popup = pending
        fetchDefinitions(for: pending, pageSize: 8)
    }

    func loadMoreDefinitions() {
        guard let current = popup, current.progress != nil, current.hasMoreDefinitions,
              !current.isLoadingMore, !changingProfile else { return }
        popup?.isLoadingMore = true
        fetchDefinitions(for: current, pageSize: 24)
    }

    func retryEmptyLookup(_ id: UUID) {
        guard let panel = popup, panel.id == id, panel.definitions?.isEmpty == true else { return }
        showLookup(panel.request)
    }

    private func fetchDefinitions(for panel: LookupPanel, pageSize: Int) {
        let storage = storage
        let rules = activeProfile?.inflectionLanguage.flatMap { installedPacks[$0] }
        let initial = panel.progress == nil
        lookupTask = Task {
            do {
                let page = try await storage.lookupPage(panel.request, rules: rules,
                                                        progress: panel.progress, pageSize: pageSize)
                let definitions = page.definitions
                let savedDecks = try await storage.savedDecks(for: definitions)
                guard !Task.isCancelled, popup?.id == panel.id else { return }
                popup?.savedDecks.merge(savedDecks) { $0.union($1) }
                let previous = popup?.definitions ?? []
                popup?.definitions = previous + definitions
                popup?.selection = page.selection
                popup?.progress = page.progress
                popup?.hasMoreDefinitions = page.hasMore
                popup?.isLoadingMore = false
                if definitions.isEmpty, initial {
                    popup?.setup = page.setup
                    popup?.inflectionIndexReady = page.inflectionIndexReady
                }
            } catch {
                guard !Task.isCancelled, popup?.id == panel.id else { return }
                popup?.isLoadingMore = false
                if initial { popup?.message = error.localizedDescription }
                else { self.error = error.localizedDescription }
            }
        }
    }

    func isSaved(_ definition: Definition) -> Bool {
        guard let deckID = learning?.selectedDeckID else { return false }
        return popup?.savedDecks[definition.id]?.contains(deckID) == true
    }

    func save(_ definition: Definition, to deckID: Int64, studyContext: StudyContext?) async {
        guard !changingProfile, !changingDeck, deckID == learning?.selectedDeckID else { return }
        let storage = storage
        do {
            try await storage.save(definition, to: deckID, studyContext: studyContext)
            guard self.storage === storage else { return }
            if popup?.definitions?.contains(definition) == true {
                popup?.savedDecks[definition.id, default: []].insert(deckID)
            }
            for index in lookupHistory.indices where lookupHistory[index].definitions?.contains(definition) == true {
                lookupHistory[index].savedDecks[definition.id, default: []].insert(deckID)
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
    @State private var importProfileID: String?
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
            var assets: [String: Data] = [:]
            if let encoded = process.environment["BROWLINGO_TEST_PACK_CATALOG"],
               let bytes = Data(base64Encoded: encoded), let catalog = try? LanguagePackCatalog.read(bytes) {
                assets["catalog.json"] = bytes
                for release in catalog.packs {
                    let key = "BROWLINGO_TEST_PACK_\(release.language.rawValue.uppercased())"
                    assets[release.filename] = process.environment[key].flatMap { Data(base64Encoded: $0) }
                }
            }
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
                    BrowserView(browser: browser, session: browserSession, library: library,
                                isActive: section == .browser, importDictionary: openDictionaryImporter)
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
                LearningView(library: library, isActive: section == .learning, testIndexRows: wordIndexFixture,
                             testTextImport: testSession != nil && ProcessInfo.processInfo.environment["BROWLINGO_TEST_TEXT_IMPORT"] == "1")
                    .id(library.activeProfile?.id)
                #else
                LearningView(library: library, isActive: section == .learning)
                    .id(library.activeProfile?.id)
                #endif
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                NavigationStack {
                    SettingsView(library: library, dictionaries: installedDictionarySettings,
                                 importDictionary: openDictionaryImporter)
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
            let profileID = importProfileID
            switch result {
            case .success(let url):
                Task {
                    guard library.activeProfile?.id == profileID else { return }
                    await library.importDictionary(url)
                }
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

    private func openDictionaryImporter() {
        guard let profileID = library.activeProfile?.id, !library.profileControlsDisabled else { return }
        importProfileID = profileID
        showingImporter = true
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
            if let testSession, ProcessInfo.processInfo.environment["BROWLINGO_TEST_DICTIONARY_PICKER"] == "1",
               let url = Bundle.main.url(forResource: "TestDictionary", withExtension: "zip"),
               let data = try? Data(contentsOf: url) {
                DictionaryPickerFixtureExport(fixture: DictionaryPickerFixture(data: data),
                                              filename: "FirstDictionary-\(testSession.uuidString.prefix(8))")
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
                Button("Import Dictionary…", systemImage: "square.and.arrow.down", action: openDictionaryImporter)
                    .disabled(library.profileControlsDisabled || library.activeProfile == nil)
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
            (BrowserEdgeExperiment.enabled ? "TestBrowserEdges" :
                (library.fixtureTranslation ? "TestTranslationPage" : (wordIndexFixture ? "TestStudyIndexPage" : name)))
        browserSession.configure(profile: id, file: file, testFixture: fixture, restoreFixture: restoreBrowserFixture)
        #else
        browserSession.configure(profile: id, file: file, testFixture: nil, restoreFixture: false)
        #endif
    }
}

#if DEBUG
private struct DictionaryPickerFixture: FileDocument {
    static let readableContentTypes: [UTType] = [.zip]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct DictionaryPickerFixtureExport: View {
    let fixture: DictionaryPickerFixture
    let filename: String
    @State private var exporting = false

    var body: some View {
        Button("Save fixture ZIP to Files") { exporting = true }
            .fileExporter(isPresented: $exporting, document: fixture, contentType: .zip, defaultFilename: filename) { _ in }
    }
}
#endif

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
    let importDictionary: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var lookupInput = ""
    @State private var address = ""
    @State private var browserBarHeight: CGFloat = 0
    @State private var experimentBarFrame = CGRect.zero
    @State private var experimentMode = BrowserEdgeExperiment.Mode.guarded
    @State private var experimentAppearance = BrowserEdgeExperiment.Appearance.automatic
    @State private var experimentMetrics = ""
    @State private var sheet: PageSheet?
    @State private var showingLookupDetails = false
    @State private var lookupDetailsAtReadingHeight = false
    @State private var lookupDetailsSource: DictionaryLookupDetails.Source?
    @State private var showingDictionaryAssignments = false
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

    private var browserTopOverlap: CGFloat {
        guard isActive, sheet == nil, !editingAddress, browser.page != nil, !browser.isProtectedVideoPage,
              translation.status == nil, browser.error == nil, session.error == nil else { return 0 }
        return browserBarHeight
    }

    private var isPageSaved: Bool {
        guard let saveAddress else { return false }
        return library.readingPages.contains { $0.url == saveAddress }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                browserBar
                    .background {
                        if browserTopOverlap > 0 {
                            BrowserTopEdgeHost(scrollView: browser.webView.scrollView)
                                .allowsHitTesting(false)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { browserBarHeight = $0 }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        if BrowserEdgeExperiment.enabled { experimentBarFrame = frame }
                    }
                    .zIndex(1)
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
                    if BrowserEdgeExperiment.enabled {
                        GeometryReader { nominal in
                            let experiment = BrowserEdgeExperiment(
                                mode: browserTopOverlap > 0 ? experimentMode : .baseline,
                                toolbarBottom: experimentBarFrame.maxY,
                                nominalBottom: nominal.frame(in: .global).maxY,
                                updateAppearance: { experimentAppearance = $0 })
                            pageViewport(marks, experiment: experiment)
                                .ignoresSafeArea(.container, edges: experiment.mode == .baseline ? [] : .vertical)
                        }
                    } else {
                        pageViewport(marks)
                    }
                }
                .padding(.top, -browserTopOverlap)
            }
            .overlay(alignment: .leading) {
                if BrowserEdgeExperiment.enabled && !experimentMetrics.isEmpty {
                    Text(verbatim: experimentMetrics)
                        .font(.system(size: 7))
                        .lineLimit(1)
                        .frame(width: 68, height: 12)
                        .accessibilityLabel(Text(verbatim: experimentMetrics))
                        .accessibilityIdentifier("browser.edge-metrics")
                        .allowsHitTesting(false)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear(perform: updateAddress)
            .onChange(of: browser.currentURL) { _, _ in updateAddress() }
            // The browser owns the full sheet independently of the transient word preview.
            .sheet(isPresented: $showingLookupDetails, onDismiss: { lookupDetailsSource = nil }) {
                DictionaryLookupDetails(library: library, startsAtReadingHeight: lookupDetailsAtReadingHeight,
                                        source: lookupDetailsSource,
                                        close: { showingLookupDetails = false })
            }
            .sheet(isPresented: $showingDictionaryAssignments) {
                NavigationStack {
                    ProfileDictionarySettings(library: library)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showingDictionaryAssignments = false }
                            }
                        }
                }
            }
        }
        .onChange(of: library.popup == nil) { _, closed in
            if closed { showingLookupDetails = false }
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            if edgeFixtureIsActive { Task { await measureEdgeFixture(trigger: "keyboard-open") } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            if edgeFixtureIsActive { Task { await measureEdgeFixture(trigger: "keyboard-closed") } }
        }
        #endif
        .onChange(of: library.activeProfile?.id) { _, _ in
            highlightsEnabled = false
            sheet = nil
            showingDictionaryAssignments = false
        }
        .onChange(of: isActive && sheet == nil ? library.popup?.selection : nil) { _, selection in
            browser.updateDictionarySelection(selection)
        }
        .task(id: translationContext) {
            await translation.synchronize(translationContext, in: browser, library: library)
        }
        .onChange(of: browser.translationChangedToken) { _, token in translation.pageChanged(token) }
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

    private func openDictionarySetup(_ setup: DictionaryLookupSetup) {
        switch setup {
        case .importDictionary: importDictionary()
        case .dictionaryAssignments: showingDictionaryAssignments = true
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
                case .stale(let message):
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Page changed. Refresh translation.")
                            .accessibilityIdentifier("translation.status")
                        if let message {
                            Text(verbatim: message).accessibilityIdentifier("translation.message")
                        }
                    }
                    .font(.footnote)
                case .restoreRequired:
                    Text(verbatim: WebTranslationIssue.alreadyTranslated.localizedDescription)
                        .font(.footnote)
                        .accessibilityIdentifier("translation.message")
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
            if translation.pagePair != nil {
                Button("Refresh Translation", systemImage: "arrow.clockwise") {
                    Task { await translation.refresh(in: browser, library: library) }
                }
                .disabled(translation.status == .translating)
            }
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

    private func pageViewport(_ marks: [PageHighlightMark], experiment: BrowserEdgeExperiment? = nil) -> some View {
        BrowserWebViewport(webView: browser.webView, topOverlap: browserTopOverlap, experiment: experiment)
            .overlay {
                if !marks.isEmpty { PageHighlightOverlay(marks: marks) }
            }
            .overlay {
                if !browser.hasOpenedPage {
                    ContentUnavailableView("Open a website", systemImage: "safari",
                                           description: Text("Enter an address or search to start reading."))
                }
            }
            .overlay {
                if isActive, !browser.isProtectedVideoPage, sheet == nil, let popup = library.popup {
                    // The keyboard or a scroll can move the source while a lookup sheet is open.
                    let anchor = popup.request.anchor.flatMap {
                        $0.viewportRevision == browser.viewportRevision ? $0 : nil
                    }
                    LookupPlacement(anchor: anchor, upperHalf: popup.request.upperHalf,
                                    insets: browser.webView.scrollView.adjustedContentInset) {
                        DictionaryPopupView(popup: popup, library: library, close: browser.resetReading,
                                            compact: true, detailsPresented: showingLookupDetails,
                                            showDetails: { openLookupDetails(for: popup, anchor: anchor) },
                                            performSetup: openDictionarySetup)
                            .accessibilityHidden(showingDictionaryAssignments)
                    }
                }
            }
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
            #if DEBUG
            if edgeFixtureIsActive {
                edgeExperimentMenu
            }
            #endif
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

    #if DEBUG
    private var edgeFixtureIsActive: Bool {
        BrowserEdgeExperiment.enabled && isActive && browser.webView.url?.lastPathComponent == "TestBrowserEdges.html"
    }

    private var edgeExperimentMenu: some View {
        Menu("Browser edge experiment") {
            Button("Baseline viewport") { experimentMode = .baseline }
            Button("Obscured viewport") { experimentMode = .obscured }
            Button("Paired viewport") { experimentMode = .paired }
            Button("Guarded viewport") { experimentMode = .guarded }
            Button("Probe under-page color") { browser.webView.underPageBackgroundColor = .systemPink }
            Button("Restore under-page color") { browser.webView.underPageBackgroundColor = nil }
            Button("Show native top effect") { browser.webView.scrollView.topEdgeEffect.isHidden = false }
            Menu("Fixture surface") {
                ForEach(["plain", "top", "bottom", "both", "changed", "light-top", "mixed", "mixed-bottom", "sticky"], id: \.self) { name in
                    Button("Fixture \(name)") {
                        Task {
                            _ = try? await browser.webView.callAsyncJavaScript(
                                "document.body.className = name; window.scrollTo(0, 0);",
                                arguments: ["name": name], in: nil, contentWorld: .world(name: "EdgeFixture")
                            )
                        }
                    }
                }
            }
            Button("Measure edge fixture") { Task { await measureEdgeFixture() } }
        }
    }

    private func measureEdgeFixture(trigger: String = "manual") async {
        experimentMetrics = "Measuring"
        let web = browser.webView
        let script = """
            const measure = id => {
              const e = document.getElementById(id);
              const r = e.getBoundingClientRect();
              return [r.left,r.top,r.right,r.bottom,getComputedStyle(e).position,getComputedStyle(e).backgroundColor,
                      getComputedStyle(e).display,Boolean(e.querySelector("[data-pressed]") || e.hasAttribute("data-pressed"))];
            };
            const v = window.visualViewport;
            return JSON.stringify({mode:document.body.className, dark:matchMedia("(prefers-color-scheme: dark)").matches,
              scroll:[scrollX,scrollY], viewport:[innerWidth,innerHeight,v.width,v.height,v.offsetTop,v.pageTop,v.scale],
              documentHeight:document.scrollingElement.scrollHeight, focus:document.activeElement.id,
              top:measure("top"),bottom:measure("bottom"),sticky:measure("sticky"),
              zone:measure("sticky-zone"),heading:measure("fixture-heading"),first:measure("first"),
              last:measure("last"),word:measure("lookup-word")});
            """
        let result = try? await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .world(name: "EdgeFixture"))
        let scroll = web.scrollView
        let window = web.window
        let color = web.underPageBackgroundColor?.resolvedColor(with: web.traitCollection)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        experimentMetrics = "mode=\(experimentMode) trigger=\(trigger) measurement=\(UUID()) window=\(String(describing: window?.bounds)) "
            + "web=\(web.convert(web.bounds, to: window)) chrome=\(experimentBarFrame) "
            + "obscured=\(web.obscuredContentInsets) safe=\(web.safeAreaInsets) adjusted=\(scroll.adjustedContentInset) "
            + "content=\(scroll.contentInset) offset=\(scroll.contentOffset) contentSize=\(scroll.contentSize) "
            + "topHidden=\(scroll.topEdgeEffect.isHidden) bottomHidden=\(scroll.bottomEdgeEffect.isHidden) "
            + "underPage=[\(red),\(green),\(blue),\(alpha)] edgeTop=\(experimentAppearance.top) "
            + "edgeBottom=\(experimentAppearance.bottom) lightInk=\(String(describing: experimentAppearance.lightInk)) "
            + "statusActual=\(window?.windowScene?.statusBarManager?.statusBarStyle.rawValue ?? -1) "
            + "JS=\(result as? String ?? "unavailable")"
    }
    #endif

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
        library.lookup(LookupRequest(candidates: [word], upperHalf: true, japanese: japanese,
                                     dictionaryInput: .field(word)))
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

    private func openLookupDetails(for popup: LookupPanel, anchor: LookupAnchor?) {
        lookupDetailsAtReadingHeight = anchor != nil && horizontalSizeClass == .compact &&
            verticalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
        lookupDetailsSource = nil
        if lookupDetailsAtReadingHeight, let anchor {
            let excerpt = popup.request.studyContext?.excerpt
            let tappedText = popup.selection?.text ?? popup.request.sourceWord
            if let phrase = [excerpt, tappedText].compactMap({ $0 }).first(where: {
                !$0.isEmpty && $0.utf16.count <= 64
            }) {
                lookupDetailsSource = .init(phrase: phrase, anchor: anchor, webView: browser.webView)
            }
        }
        showingLookupDetails = true
    }

    private func submitAddress() {
        editingAddress = false
        browser.open(address, searchFor: library.searchSettings(for:))
    }
}

@MainActor
struct DictionaryPopupView: View {
    let popup: LookupPanel
    let library: LibraryModel
    let close: () -> Void
    let compact: Bool
    let detailsPresented: Bool
    let showDetails: (() -> Void)?
    let performSetup: ((DictionaryLookupSetup) -> Void)?
    @State private var showingDetails = false

    init(popup: LookupPanel, library: LibraryModel, close: @escaping () -> Void, compact: Bool = false,
         detailsPresented: Bool = false,
         showDetails: (() -> Void)? = nil, performSetup: ((DictionaryLookupSetup) -> Void)? = nil) {
        self.popup = popup
        self.library = library
        self.close = close
        self.compact = compact
        self.detailsPresented = detailsPresented
        self.showDetails = showDetails
        self.performSetup = performSetup
    }

    var body: some View {
        let previewCovered = detailsPresented || showingDetails
        DictionaryLookupContent(popup: popup, library: library, close: close,
                                expand: compact ? (showDetails ?? { showingDetails = true }) : nil,
                                performSetup: performSetup)
            .padding(compact ? 10 : 14)
            .frame(maxWidth: 520, alignment: .leading)
            .glassEffect(in: .rect(cornerRadius: compact ? 18 : 24))
            // Keep the presentation host mounted and remove the card from the sheet's translucent backdrop.
            .opacity(previewCovered ? 0 : 1)
            .allowsHitTesting(!previewCovered)
            .accessibilityHidden(previewCovered)
            .sheet(isPresented: $showingDetails) {
                DictionaryLookupDetails(library: library, close: { showingDetails = false })
            }
    }
}

@MainActor
struct DictionaryLookupDetails: View {
    @MainActor
    struct Source {
        let phrase: String
        weak var webView: WKWebView?
        let viewport: CGRect
        let scrollOffset: CGPoint
        let zoomScale: CGFloat
        let rect: CGRect

        init(phrase: String, anchor: LookupAnchor, webView: WKWebView) {
            self.phrase = phrase
            self.webView = webView
            viewport = webView.bounds.inset(by: webView.scrollView.adjustedContentInset)
            scrollOffset = webView.scrollView.contentOffset
            zoomScale = webView.scrollView.zoomScale
            rect = anchor.rect(in: viewport)
        }

        func currentView(in window: UIWindow) -> WKWebView? {
            guard !rect.isEmpty, let webView, webView.window === window,
                  webView.bounds.inset(by: webView.scrollView.adjustedContentInset) == viewport,
                  webView.scrollView.contentOffset == scrollOffset,
                  webView.scrollView.zoomScale == zoomScale else { return nil }
            return webView
        }
    }

    private static let readingHeight = PresentationDetent.fraction(0.36)
    let library: LibraryModel
    let close: () -> Void
    private let source: Source?
    private let restingDetent: PresentationDetent
    @State private var detent: PresentationDetent
    @State private var sourceCovered = false

    init(library: LibraryModel, startsAtReadingHeight: Bool = false, source: Source? = nil,
         close: @escaping () -> Void) {
        self.library = library
        self.close = close
        self.source = source
        let restingDetent = startsAtReadingHeight ? Self.readingHeight : .medium
        self.restingDetent = restingDetent
        _detent = State(initialValue: restingDetent)
    }

    var body: some View {
        NavigationStack {
            if let current = library.popup {
                DictionaryLookupContent(popup: current, library: library, close: close, expand: nil,
                                        performSetup: nil, sourcePhrase: sourceCovered ? source?.phrase : nil)
                    .padding()
                    .navigationTitle("Dictionary lookup")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .background {
            if let source {
                LookupSheetCoverage(source: source, covered: $sourceCovered)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .presentationDetents([restingDetent, .large], selection: $detent)
    }
}

@MainActor
private struct LookupSheetCoverage: UIViewRepresentable {
    let source: DictionaryLookupDetails.Source
    @Binding var covered: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.source = source
        view.report = { value in if covered != value { covered = value } }
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.stop()
    }

    final class Probe: UIView {
        var source: DictionaryLookupDetails.Source?
        var report: ((Bool) -> Void)?
        private var displayLink: CADisplayLink?
        private weak var presentedView: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(sample))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 15)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            presentedView = nil
        }

        @objc private func sample() {
            guard let source, let window, let origin = source.currentView(in: window) else {
                report?(false)
                return
            }
            if presentedView == nil {
                presentedView = sequence(first: self as UIResponder, next: { $0.next })
                    .compactMap { ($0 as? UIViewController)?.sheetPresentationController?.presentedView }
                    .first { isDescendant(of: $0) }
            }
            guard let sheet = presentedView, sheet.window === window else { return }
            // A detent can move the sheet before either host lays out again.
            if let screen = window.layer.presentation(),
               let sheetLayer = sheet.layer.presentation(), let sourceLayer = origin.layer.presentation() {
                report?(sheetLayer.convert(sheetLayer.bounds, to: screen)
                    .intersects(sourceLayer.convert(source.rect, to: screen)))
            } else {
                report?(sheet.convert(sheet.bounds, to: window).intersects(origin.convert(source.rect, to: window)))
            }
        }
    }
}

@MainActor
private struct DictionaryLookupContent: View {
    private struct PendingSave: Identifiable {
        let definition: Definition
        let deck: LearningDeck
        let studyContext: StudyContext?
        var id: Int64 { definition.id }
    }

    let popup: LookupPanel
    let library: LibraryModel
    let close: () -> Void
    let expand: (() -> Void)?
    let performSetup: ((DictionaryLookupSetup) -> Void)?
    var sourcePhrase: String? = nil
    @State private var pendingSave: PendingSave?
    private var compact: Bool { expand != nil }

    var body: some View {
        Group {
            if compact {
                ViewThatFits(in: .vertical) {
                    preview
                    ScrollView { preview }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    if let sourcePhrase {
                        Text("From the page: \(sourcePhrase)")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("lookup.source-phrase")
                    }
                    if let word = popup.selection?.text ?? popup.request.sourceWord,
                       let term = popup.definitions?.first?.term,
                       word.caseInsensitiveCompare(term) != .orderedSame,
                       sourcePhrase?.range(of: word, options: .caseInsensitive) == nil {
                        Text("Looked up: \(word)").font(.caption).foregroundStyle(.secondary)
                    }
                    if let message = popup.message {
                        Text(message).font(.subheadline)
                    } else if let setup = popup.setup {
                        setupContent(setup)
                    } else if popup.definitions?.isEmpty == true {
                        emptyLookup
                    } else if let definitions = popup.definitions {
                        destinationMenu
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(definitions) { definition in
                                    definitionRow(definition, lines: 0)
                                }
                                if popup.hasMoreDefinitions {
                                    Button("Load more definitions", action: library.loadMoreDefinitions)
                                        .disabled(popup.isLoadingMore)
                                }
                            }
                        }
                        .id(popup.id)
                    } else {
                        ProgressView("Looking up…")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictionary lookup")
        .accessibilityIdentifier("lookup.card")
        .sheet(item: $pendingSave) { item in
            DeckLanguageEditor(library: library, deck: item.deck) { language in
                if await library.assignDeckLanguage(item.deck.id, language: language) {
                    await library.save(item.definition, to: item.deck.id, studyContext: item.studyContext)
                }
            }
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 3) {
            heading
            if let message = popup.message {
                Text(message).font(.subheadline)
            } else if let setup = popup.setup {
                setupContent(setup)
            } else if popup.definitions?.isEmpty == true {
                emptyLookup
            } else if let definition = popup.definitions?.first {
                definitionRow(definition, lines: 3)
                HStack {
                    destinationMenu
                    Spacer(minLength: 4)
                    if let expand {
                        Button(action: expand) {
                            Label("Show all definitions", systemImage: "arrow.up.left.and.arrow.down.right")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("lookup.expand")
                    }
                }
            } else {
                ProgressView("Looking up…").font(.subheadline)
            }
        }
    }

    @ViewBuilder
    private var emptyLookup: some View {
        Text("No definition found.").font(.subheadline)
        let status = library.inflectedLookupStatus
        switch status {
        case .ready where popup.inflectionIndexReady != false:
            EmptyView()
        case .ready:
            if let label = status.label { Text(label).font(.footnote).foregroundStyle(.secondary) }
            Button("Try Again") { library.retryEmptyLookup(popup.id) }.buttonStyle(.bordered)
        default:
            if let label = status.label { Text(label).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private func setupContent(_ setup: DictionaryLookupSetup) -> some View {
        switch setup {
        case .importDictionary:
            if let performSetup {
                Text("No dictionaries installed.").font(.subheadline)
                if library.importing {
                    ProgressView("Importing dictionary…").font(.subheadline)
                } else {
                    Button("Import Dictionary…", systemImage: "square.and.arrow.down") { performSetup(setup) }
                        .buttonStyle(.bordered)
                        .disabled(library.profileControlsDisabled)
                }
            } else {
                Text("Add a dictionary in Settings → Import Dictionary…").font(.subheadline)
            }
        case .dictionaryAssignments:
            if let performSetup {
                Text("No dictionaries enabled for this profile.").font(.subheadline)
                Button("Dictionary Assignments", systemImage: "books.vertical") { performSetup(setup) }
                    .buttonStyle(.bordered)
            } else {
                Text("Enable a dictionary for this profile in Settings → Dictionary Assignments.").font(.subheadline)
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 6) {
            if library.canGoBackInLookup {
                Button("Previous lookup", systemImage: "chevron.backward", action: library.goBackInLookup)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("lookup.back")
            }
            Text(popup.definitions?.first?.term ?? popup.request.sourceWord ?? popup.request.candidates.first ?? "")
                .font(.headline)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button(action: close) {
                Label("Close definition", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("lookup.close")
        }
    }

    private func definitionRow(_ definition: Definition, lines: Int) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                if !definition.reading.isEmpty, definition.reading != definition.term {
                    Text(definition.reading).font(.subheadline).foregroundStyle(.secondary)
                }
                LookupGlossaryText(text: definition.text, lines: lines) { offset in
                    library.lookUpDefinitionWord(in: definition.text, at: offset)
                }
                .accessibilityRepresentation { Text(verbatim: definition.text) }
                Text(verbatim: definition.dictionary).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { saveWord(definition) } label: {
                Label(library.isSaved(definition) ? "Saved" : "Save word",
                      systemImage: library.isSaved(definition) ? "checkmark" : "bookmark")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.glass)
            .disabled(library.learning?.selectedDeck == nil || library.changingDeck || library.isSaved(definition))
        }
    }

    @ViewBuilder
    private var destinationMenu: some View {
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
                    Label("Choose Save Deck", systemImage: "tray").font(.subheadline)
                }
            }
            .accessibilityLabel(deck.map { String(localized: "Save to \($0.name)") }
                                ?? String(localized: "Choose Save Deck"))
            .accessibilityIdentifier("lookup.save-deck")
            .disabled(library.changingDeck)
        }
    }

    private func saveWord(_ definition: Definition) {
        guard let deck = library.learning?.selectedDeck else { return }
        let context = popup.request.studyContext
        if deck.language == nil {
            pendingSave = PendingSave(definition: definition, deck: deck, studyContext: context)
        } else {
            Task { await library.save(definition, to: deck.id, studyContext: context) }
        }
    }
}

@MainActor
private struct LookupGlossaryText: UIViewRepresentable {
    let text: String
    let lines: Int
    let onTap: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap)))
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onTap = onTap
        view.textContainer.maximumNumberOfLines = lines
        view.textContainer.lineBreakMode = lines == 0 ? .byWordWrapping : .byTruncatingTail
        view.font = .preferredFont(forTextStyle: lines == 0 ? .body : .subheadline)
        view.textColor = .label
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    @MainActor
    final class Coordinator: NSObject {
        var onTap: ((Int) -> Void)?

        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? UITextView, let onTap else { return }
            let point = recognizer.location(in: view)
            let layout = view.layoutManager
            let container = view.textContainer
            let glyph = layout.glyphIndex(for: point, in: container)
            let displayed = layout.glyphRange(for: container)
            guard NSLocationInRange(glyph, displayed),
                  !NSLocationInRange(glyph, layout.truncatedGlyphRange(inLineFragmentForGlyphAt: glyph)),
                  layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point)
            else { return }
            onTap(layout.characterIndexForGlyph(at: glyph))
        }
    }
}

struct LookupPlacement: Layout {
    let anchor: LookupAnchor?
    let upperHalf: Bool
    let insets: UIEdgeInsets

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let panel = subviews.first else { return }
        let viewport = bounds.inset(by: insets)
        let safe = viewport.insetBy(dx: 8, dy: 8)
        guard safe.width > 0, safe.height > 0 else { return }
        let width = min(326, safe.width)
        let ideal = panel.sizeThatFits(ProposedViewSize(width: width, height: nil)).height

        guard let anchor else {
            let height = min(ideal, safe.height)
            panel.place(at: CGPoint(x: safe.midX - width / 2, y: upperHalf ? safe.maxY - height : safe.minY),
                        anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
            return
        }
        let source = anchor.rect(in: viewport)
        let top = source.minY
        let bottom = source.maxY
        let above = max(0, top - 8 - safe.minY)
        let below = max(0, safe.maxY - (bottom + 8))
        let placeBelow = below >= ideal || below >= above
        let height = min(ideal, placeBelow ? below : above)
        let x = min(max(source.midX - width / 2, safe.minX), safe.maxX - width)
        let y = placeBelow ? bottom + 8 : top - 8 - height
        panel.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: height))
    }
}

@MainActor
private struct BrowserTopEdgeHost: UIViewRepresentable {
    let scrollView: UIScrollView

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.isUserInteractionEnabled = false
        let interaction = UIScrollEdgeElementContainerInteraction()
        interaction.edge = .top
        interaction.scrollView = scrollView
        host.addInteraction(interaction)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {}
}

@MainActor
private struct BrowserEdgeExperiment {
    enum Mode: Equatable { case baseline, obscured, paired, guarded }

    enum EdgeMode: Equatable {
        case automatic, pinned, systemFallback
    }

    struct Appearance: Equatable {
        var top: EdgeMode = .automatic
        var bottom: EdgeMode = .automatic
        var lightInk: Bool?

        static let automatic = Self()
    }

    static var enabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["BROWLINGO_TEST_LIBRARY"] != nil &&
            ProcessInfo.processInfo.environment["BROWLINGO_TEST_BROWSER_EDGES"] == "1"
        #else
        false
        #endif
    }

    let mode: Mode
    let toolbarBottom: CGFloat
    let nominalBottom: CGFloat
    let updateAppearance: (Appearance) -> Void
}

@MainActor
private final class BrowserEdgeEvidence: NSObject, WKScriptMessageHandler {
    enum Surface {
        case plain, uncertain, solid(Double)

        init(_ value: Any) {
            if let channels = value as? [Double], channels.count == 3,
               channels.allSatisfy({ (0...255).contains($0) }) {
                let linear = channels.map {
                    let sRGB = $0 / 255
                    return sRGB <= 0.04045 ? sRGB / 12.92 : pow((sRGB + 0.055) / 1.055, 2.4)
                }
                self = .solid(0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2])
            } else {
                self = value as? String == "plain" ? .plain : .uncertain
            }
        }
    }

    private static let world = WKContentWorld.world(name: "BrowlingoBrowserEdges")
    private static let handler = "browserEdgeEvidence"
    private static let source = Bundle.main.url(forResource: "BrowserEdgeEvidence", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private weak var webView: WKWebView?
    private var token: String?
    private var loading: NSKeyValueObservation?
    private let receive: (Surface, Surface) -> Void

    init(webView: WKWebView, receive: @escaping (Surface, Surface) -> Void) {
        self.webView = webView
        self.receive = receive
        super.init()
        webView.configuration.userContentController.add(self, contentWorld: Self.world, name: Self.handler)
        loading = webView.observe(\.isLoading) { [weak self] _, _ in
            Task { @MainActor in self?.navigationChanged() }
        }
        navigationChanged()
    }

    func stop() {
        loading = nil
        let previous = token
        token = nil
        guard let webView else { return }
        self.webView = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler,
                                                                                 contentWorld: Self.world)
        if let previous {
            webView.callAsyncJavaScript(
                "if (globalThis.browlingoBrowserEdges?.token === token) globalThis.browlingoBrowserEdges.stop()",
                arguments: ["token": previous], in: nil, contentWorld: Self.world, completionHandler: nil)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let token, message.frameInfo.isMainFrame, message.webView === webView,
              let body = message.body as? [String: Any], body["token"] as? String == token,
              let serialized = body["evidence"] as? String,
              let pair = try? JSONSerialization.jsonObject(with: Data(serialized.utf8)) as? [Any],
              pair.count == 2 else { return }
        receive(Surface(pair[0]), Surface(pair[1]))
    }

    private func navigationChanged() {
        guard let webView else { return }
        if webView.isLoading {
            token = nil
            receive(.uncertain, .uncertain)
        } else if token == nil, let source = Self.source {
            let next = UUID().uuidString
            token = next
            webView.callAsyncJavaScript(source, arguments: ["token": next], in: nil,
                                        contentWorld: Self.world, completionHandler: nil)
        }
    }
}

@MainActor
private struct BrowserWebViewport: UIViewControllerRepresentable {
    let webView: WKWebView
    let topOverlap: CGFloat
    var experiment: BrowserEdgeExperiment? = nil

    func makeUIViewController(context: Context) -> Container {
        let container = Container(webView: webView)
        container.apply(topOverlap: topOverlap, experiment: experiment)
        return container
    }

    func updateUIViewController(_ container: Container, context: Context) {
        container.apply(topOverlap: topOverlap, experiment: experiment)
    }

    static func dismantleUIViewController(_ container: Container, coordinator: ()) {
        guard container.webView.superview === container.view else { return }
        container.apply(topOverlap: 0, experiment: nil)
        container.webView.removeFromSuperview()
    }

    final class Container: UIViewController {
        let webView: WKWebView
        private let viewport = ViewportView()
        private var experiment: BrowserEdgeExperiment?
        private var legacyOverlap: CGFloat = 0
        private var statusStyle: UIStatusBarStyle = .default
        private var edgeTrialActive = false
        private var evidence: BrowserEdgeEvidence?
        private var surfaces: (top: BrowserEdgeEvidence.Surface, bottom: BrowserEdgeEvidence.Surface) = (.uncertain, .uncertain)
        private var appearance = BrowserEdgeExperiment.Appearance.automatic
        private var settle: Task<Void, Never>?
        private let initialAdjustment: UIScrollView.ContentInsetAdjustmentBehavior
        private let initialContentInset: UIEdgeInsets
        private let initialBottomEffect: (style: UIScrollEdgeEffect.Style, hidden: Bool)

        init(webView: WKWebView) {
            self.webView = webView
            let scroll = webView.scrollView
            initialAdjustment = scroll.contentInsetAdjustmentBehavior
            initialContentInset = scroll.contentInset
            initialBottomEffect = (scroll.bottomEdgeEffect.style, scroll.bottomEdgeEffect.isHidden)
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(webView:)") }

        override func loadView() {
            view = viewport
            webView.translatesAutoresizingMaskIntoConstraints = false
            viewport.addSubview(webView)
            for fallback in [viewport.topFallback, viewport.bottomFallback] {
                fallback.isUserInteractionEnabled = false
                fallback.isHidden = true
                fallback.backgroundColor = .systemBackground
                viewport.addSubview(fallback)
            }
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: viewport.topAnchor),
                webView.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: viewport.bottomAnchor)
            ])
        }

        override var preferredStatusBarStyle: UIStatusBarStyle { statusStyle }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if let experiment, experiment.mode != .baseline {
                updateInsets()
            }
        }

        func apply(topOverlap: CGFloat, experiment: BrowserEdgeExperiment?) {
            self.experiment = experiment
            legacyOverlap = topOverlap
            updateInsets()
        }

        private func updateInsets() {
            let scroll = webView.scrollView
            if let experiment, experiment.mode != .baseline, let window = viewport.window {
                let frame = viewport.convert(viewport.bounds, to: window)
                guard experiment.toolbarBottom > 0, experiment.nominalBottom > experiment.toolbarBottom,
                      frame.width > 0, frame.height > 0 else { return }
                let covered = UIEdgeInsets(top: max(0, experiment.toolbarBottom - frame.minY), left: 0,
                                           bottom: max(0, frame.maxY - experiment.nominalBottom), right: 0)
                guard covered.top + covered.bottom < frame.height else { return }
                let coverageChanged = viewport.coveredTop != covered.top || viewport.coveredBottom != covered.bottom
                viewport.coveredTop = covered.top
                viewport.coveredBottom = covered.bottom
                if coverageChanged { viewport.setNeedsLayout() }
                if additionalSafeAreaInsets != .zero { additionalSafeAreaInsets = .zero }
                let paired = experiment.mode == .paired || experiment.mode == .guarded
                let adjustment: UIScrollView.ContentInsetAdjustmentBehavior = paired ? .never : initialAdjustment
                let padding = paired ? covered : initialContentInset
                if scroll.contentInsetAdjustmentBehavior != adjustment { scroll.contentInsetAdjustmentBehavior = adjustment }
                if scroll.contentInset != padding { scroll.contentInset = padding }
                if webView.obscuredContentInsets != covered { webView.obscuredContentInsets = covered }
                if !edgeTrialActive {
                    edgeTrialActive = true
                    setContentScrollView(scroll, for: .bottom)
                    scroll.topEdgeEffect.isHidden = false
                    scroll.bottomEdgeEffect.isHidden = false
                }
                if scroll.bottomEdgeEffect.style != .soft { scroll.bottomEdgeEffect.style = .soft }
                if scroll.topEdgeEffect.style != .soft { scroll.topEdgeEffect.style = .soft }
                if experiment.mode == .guarded {
                    if evidence == nil {
                        evidence = BrowserEdgeEvidence(webView: webView) { [weak self] top, bottom in
                            self?.surfaces = (top, bottom)
                            self?.reconcileEdgesAfterLayout()
                        }
                    }
                    if coverageChanged { reconcileEdgesAfterLayout() }
                } else {
                    stopEvidence()
                }
                return
            }

            stopEvidence()
            if edgeTrialActive {
                edgeTrialActive = false
                setContentScrollView(nil, for: .bottom)
                webView.obscuredContentInsets = .zero
                scroll.contentInsetAdjustmentBehavior = initialAdjustment
                scroll.contentInset = initialContentInset
                scroll.bottomEdgeEffect.style = initialBottomEffect.style
                scroll.bottomEdgeEffect.isHidden = initialBottomEffect.hidden
            }
            viewport.coveredTop = legacyOverlap
            viewport.coveredBottom = 0
            // Give WebKit a top safe area for the controls while retaining its own scroll insets.
            if additionalSafeAreaInsets.top != legacyOverlap {
                additionalSafeAreaInsets.top = legacyOverlap
            }
            setTopEffect(hidden: legacyOverlap == 0)
        }

        private func reconcileEdgesAfterLayout() {
            reconcileEdges()
            settle?.cancel()
            // The script can report a style change before WebKit commits the corresponding native edge.
            settle = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                self?.reconcileEdges()
            }
        }

        private func reconcileEdges() {
            guard experiment?.mode == .guarded, viewport.window != nil else { return }
            let scroll = webView.scrollView
            let top = edgeMode(surface: surfaces.top, covered: viewport.coveredTop, nativePinned: scroll.topEdgeEffect.isHidden)
            let bottom = edgeMode(surface: surfaces.bottom, covered: viewport.coveredBottom, nativePinned: scroll.bottomEdgeEffect.isHidden)
            // The glass controls adapt to their own material; the status bar sits directly above the edge.
            let lightInk: Bool?
            if top == .pinned, case .solid(let luminance) = surfaces.top {
                switch appearance.lightInk {
                case .some(true): lightInk = luminance < 0.191
                case .some(false): lightInk = luminance < 0.168
                case nil: lightInk = luminance < 0.179
                }
            } else {
                lightInk = nil
            }
            setAppearance(.init(top: top, bottom: bottom, lightInk: lightInk))
        }

        private func edgeMode(surface: BrowserEdgeEvidence.Surface, covered: CGFloat,
                              nativePinned: Bool) -> BrowserEdgeExperiment.EdgeMode {
            guard covered > 0, nativePinned else { return .automatic }
            if case .solid = surface { return .pinned }
            return .systemFallback
        }

        private func setAppearance(_ next: BrowserEdgeExperiment.Appearance) {
            guard appearance != next else { return }
            appearance = next
            viewport.topFallback.isHidden = next.top != .systemFallback
            viewport.bottomFallback.isHidden = next.bottom != .systemFallback
            statusStyle = next.lightInk.map { $0 ? .lightContent : .darkContent } ?? .default
            setNeedsStatusBarAppearanceUpdate()
            Task { [weak self] in
                guard let self, self.appearance == next else { return }
                self.experiment?.updateAppearance(next)
            }
        }

        private func stopEvidence() {
            guard let evidence else { return }
            settle?.cancel()
            evidence.stop()
            self.evidence = nil
            surfaces = (.uncertain, .uncertain)
            setAppearance(.automatic)
        }

        private func setTopEffect(hidden: Bool) {
            let effect = webView.scrollView.topEdgeEffect
            if effect.style != .soft { effect.style = .soft }
            if effect.isHidden != hidden { effect.isHidden = hidden }
        }
    }

    private final class ViewportView: UIView {
        var coveredTop: CGFloat = 0
        var coveredBottom: CGFloat = 0
        let topFallback = UIView()
        let bottomFallback = UIView()

        override func layoutSubviews() {
            super.layoutSubviews()
            topFallback.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: coveredTop)
            bottomFallback.frame = CGRect(x: bounds.minX, y: bounds.maxY - coveredBottom,
                                          width: bounds.width, height: coveredBottom)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            point.y >= bounds.minY + coveredTop && point.y <= bounds.maxY - coveredBottom &&
                super.point(inside: point, with: event)
        }
    }
}

@MainActor
struct WebContent: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
