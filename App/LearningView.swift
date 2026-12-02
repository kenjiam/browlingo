import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LearningView: View {
    let library: LibraryModel
    let isActive: Bool
    var testIndexRows = false
    var testTextImport = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsNewDeck = false
    @State private var assigningLanguage: LearningDeck?
    @State private var relatedOnly = false
    @State private var deckOrder = DeckOrder.recommended
    @State private var choosingTextFile = false
    @State private var loadingTextFile = false
    @State private var textImport: LearningTextFile?
    #if DEBUG
    @State private var addingIndexRows = false
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                if let overview = library.learning {
                    VStack(alignment: .leading, spacing: 20) {
                        if let selected = overview.selectedDeck {
                            reviewSummary(selected)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Decks").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            deckControls
                            deckGroups(overview)
                        }
                    }
                    .frame(maxWidth: 580)
                    .padding()
                } else {
                    ProgressView("Loading decks…").padding()
                }
            }
            .navigationTitle("Learning")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Import text", systemImage: "square.and.arrow.down") { choosingTextFile = true }
                        .disabled(library.learning == nil || library.profileControlsDisabled || loadingTextFile)
                        .accessibilityIdentifier("learning.import-text")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("New deck", systemImage: "plus") {
                        showsNewDeck = true
                    }
                    .disabled(library.learning == nil || library.changingDeck)
                    .accessibilityIdentifier("learning.new-deck")
                }
            }
            .fileImporter(isPresented: $choosingTextFile,
                          allowedContentTypes: [.plainText, .tabSeparatedText]) { result in
                loadTextFile(result)
            }
            .sheet(item: $textImport) { file in
                LearningTextImportView(
                    file: file, library: library, selectedDeckID: library.learning?.selectedDeckID
                )
            }
            .sheet(isPresented: $showsNewDeck) { NewDeckEditor(library: library) }
            .sheet(item: $assigningLanguage) { deck in
                DeckLanguageEditor(library: library, deck: deck) { language in
                    _ = await library.assignDeckLanguage(deck.id, language: language)
                }
            }
        }
        .task(id: isActive && scenePhase == .active) {
            guard isActive, scenePhase == .active else { return }
            while !Task.isCancelled {
                await library.refreshLearning()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func loadTextFile(_ result: Result<URL, Error>) {
        loadingTextFile = true
        let storage = library.storage
        Task {
            defer { loadingTextFile = false }
            do {
                let url = try result.get()
                let document = try await Task.detached(priority: .userInitiated) { try StudyTextImport.read(url) }.value
                if storage === library.storage {
                    textImport = LearningTextFile(name: url.lastPathComponent, document: document)
                }
            } catch {
                if storage === library.storage { library.error = error.localizedDescription }
            }
        }
    }

    private func reviewSummary(_ deck: LearningDeck) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: deck.name).font(.title2.bold())
                .accessibilityIdentifier("learning.selected-deck")
            if let language = deck.language {
                Text(verbatim: language.title)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("learning.front-language")
            } else {
                Button("Assign Deck Language", systemImage: "globe") { assigningLanguage = deck }
                    .accessibilityIdentifier("learning.assign-language")
                    .disabled(library.changingDeck || library.changingProfile)
            }
            Text("\(deck.dueCount) due").font(.largeTitle.bold()).monospacedDigit()
                .accessibilityIdentifier("learning.due")
            NavigationLink {
                DeckManagementView(library: library, deckID: deck.id)
            } label: {
                Label("Manage Deck", systemImage: "ellipsis.circle")
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("learning.manage-deck")
            if deck.cardCount == 0 {
                Text("Save a word from the browser or import text to start reviewing.")
                    .foregroundStyle(.secondary)
            } else if let next = deck.nextReview, deck.dueCount == 0 {
                nextReviewLabel(next)
            }
            NavigationLink {
                StudyWordList(library: library, deck: deck)
            } label: {
                Label("Words", systemImage: "list.bullet")
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("learning.words")
            #if DEBUG
            if testTextImport, let url = Bundle.main.url(forResource: "LearningNotes", withExtension: "tsv") {
                Button("Open test text file") { loadTextFile(.success(url)) }
                    .disabled(loadingTextFile)
            }
            if testIndexRows {
                Button("Add test index rows") {
                    addingIndexRows = true
                    Task {
                        defer { addingIndexRows = false }
                        let storage = library.storage
                        do {
                            for number in 1...18 {
                                let word = Definition(id: Int64(number), term: "atlas \(number)", reading: "",
                                                      text: "Synthetic study entry.", dictionary: "Browlingo Index Fixture")
                                try await storage.save(word, to: deck.id)
                            }
                            if storage === library.storage { await library.refreshLearning() }
                        } catch { library.error = error.localizedDescription }
                    }
                }
                .disabled(addingIndexRows)
                .accessibilityIdentifier("learning.test-index-rows")
            }
            #endif
            if deck.dueCount > 0 {
                NavigationLink {
                    ReviewView(deck: deck, library: library)
                } label: {
                    Label("Review now", systemImage: "play.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(library.changingDeck)
                .accessibilityIdentifier("learning.start-review")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(in: .rect(cornerRadius: 24))
    }

    private var deckControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Related Decks Only", isOn: $relatedOnly)
                .accessibilityIdentifier("learning.related-decks")
            Picker("Sort Decks", selection: $deckOrder) {
                ForEach(DeckOrder.allCases) { order in Text(order.title).tag(order) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("learning.sort-decks")
        }
    }

    private func deckGroups(_ overview: LearningOverview) -> some View {
        let groups = Dictionary(grouping: overview.decks) { deck in
            DeckRelevance.classify(deck, languages: library.studyLanguages)
        }
        return ForEach(DeckRelevance.allCases) { relevance in
            if (!relatedOnly || relevance != .other), let group = groups[relevance] {
                Text(relevance.title)
                    .font(.subheadline.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("learning.deck-group.\(relevance.rawValue)")
                ForEach(deckOrder.sorted(group)) { deck in
                    deckRow(deck, selected: deck.id == overview.selectedDeckID)
                }
            }
        }
    }

    private func deckRow(_ deck: LearningDeck, selected: Bool) -> some View {
        let language = deck.language?.title ?? String(localized: "Language unassigned")
        let cardCount = String(localized: "\(deck.cardCount) cards", table: "DeckCounts")
        return Button {
            Task { await library.selectDeck(deck.id) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: deck.name).font(.headline)
                    Text(verbatim: language)
                        .font(.caption).foregroundStyle(Color.primary)
                    Text("\(cardCount) · \(deck.dueCount) due", tableName: "DeckCounts")
                        .font(.subheadline).foregroundStyle(Color.primary)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint).accessibilityHidden(true)
                }
            }
            .padding(14)
            .background(.thinMaterial, in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(library.changingDeck)
        .accessibilityLabel(deck.name)
        .accessibilityValue(Text("\(language), \(cardCount), \(deck.dueCount) due", tableName: "DeckCounts"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("learning.deck.\(deck.name)")
    }
}

@MainActor
private struct NewDeckEditor: View {
    let library: LibraryModel
    @State private var name = ""
    @State private var language = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Deck name", text: $name)
                Section("Front language") {
                    LanguageTagField(input: $language, languages: deckLanguageChoices(library))
                }
            }
            .navigationTitle("New deck")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        guard let tag = LanguageTag(language) else { return }
                        let deckName = name
                        dismiss()
                        Task { await library.createDeck(deckName, language: tag) }
                    }
                    .disabled(LanguageTag(language) == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("learning.create-deck")
                }
            }
        }
    }
}

@MainActor
struct DeckLanguageEditor: View {
    let library: LibraryModel
    let deck: LearningDeck
    let commit: (LanguageTag) async -> Void

    var body: some View {
        LanguageTagSheet(title: "Assign Deck Language", languages: deckLanguageChoices(library), deck: deck.name, commit: commit)
    }
}

@MainActor
private func deckLanguageChoices(_ library: LibraryModel) -> [LanguageTag] {
    let languages = library.studyLanguages
    return languages.isEmpty ? LanguageTag.suggestions : languages
}

enum DeckRelevance: String, CaseIterable, Identifiable {
    case linked, language, other
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .linked: "Linked to This Profile"
        case .language: "Matching Study Languages"
        case .other: "Other Decks"
        }
    }

    static func classify(_ deck: LearningDeck, languages: [LanguageTag]) -> Self {
        if deck.directlyLinked { return .linked }
        if let tag = deck.language, languages.contains(tag) { return .language }
        return .other
    }
}

private enum DeckOrder: String, CaseIterable, Identifiable {
    case recommended, name, due
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .recommended: "Recommended"
        case .name: "Name"
        case .due: "Most Due"
        }
    }

    func sorted(_ decks: [LearningDeck]) -> [LearningDeck] {
        decks.sorted {
            if self == .due, $0.dueCount != $1.dueCount { return $0.dueCount > $1.dueCount }
            if self != .recommended {
                let result = $0.name.localizedStandardCompare($1.name)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return $0.id < $1.id
        }
    }
}

@MainActor
private struct DeckManagementView: View {
    let library: LibraryModel
    let deckID: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDeletion = false

    var body: some View {
        Form {
            if let deck = library.learning?.decks.first(where: { $0.id == deckID }) {
                Section {
                    LabeledContent("Deck", value: deck.name)
                    LabeledContent("Front language", value: deck.language?.title ?? String(localized: "Language unassigned"))
                }
                Section {
                    Button {
                        Task { await library.setDeckLinked(deckID, linked: !deck.directlyLinked) }
                    } label: {
                        Text(deck.directlyLinked ? LocalizedStringKey("Unlink from This Profile") : "Link to This Profile")
                    }
                    .accessibilityIdentifier("learning.deck-link")
                    .disabled(library.profileControlsDisabled)
                } footer: {
                    Text("Changing the link keeps the deck and its review progress.")
                }
                Button("Delete Deck", role: .destructive) { confirmingDeletion = true }
                    .disabled(library.profileControlsDisabled)
            }
        }
        .navigationTitle("Manage Deck")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .confirmationDialog("Delete this deck from all profiles?", isPresented: $confirmingDeletion, titleVisibility: .visible) {
            Button("Delete Deck", role: .destructive) {
                dismiss()
                Task { await library.deleteDeck(deckID) }
            }
        } message: {
            Text("This removes the deck and its review progress for everyone using this device.")
        }
    }
}

@MainActor
private struct ReviewView: View {
    let deck: LearningDeck
    let library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var card: ReviewCard?
    @State private var showingAnswer = false
    @State private var loading = true
    @State private var grading = false
    @State private var nextScheduledReview: Date?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let nextScheduledReview {
                    nextReviewLabel(nextScheduledReview)
                }
                if loading {
                    ProgressView("Loading review…")
                } else if let card {
                    flashcard(card)
                    if showingAnswer {
                        ratings(for: card)
                    } else {
                        Button("Show answer", systemImage: "eye") { showingAnswer = true }
                            .buttonStyle(.glassProminent)
                            .accessibilityIdentifier("review.show-answer")
                    }
                } else {
                    ContentUnavailableView("No cards due", systemImage: "checkmark.circle")
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("review.done")
                }
            }
            .frame(maxWidth: 580)
            .padding()
        }
        .navigationTitle(deck.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadCard() }
    }

    private func flashcard(_ card: ReviewCard) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: card.word.term)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("review.term")
            if showingAnswer {
                Divider()
                if !card.word.reading.isEmpty {
                    Text(verbatim: card.word.reading).foregroundStyle(.secondary)
                }
                Text(verbatim: card.word.text).accessibilityIdentifier("review.answer")
                Text(verbatim: card.word.dictionary).font(.caption).foregroundStyle(.secondary)
                if let context = card.studyContext {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Original context").font(.subheadline.weight(.semibold))
                        Text(verbatim: context.excerpt).accessibilityIdentifier("review.excerpt")
                        if let label = context.sourceLabel {
                            Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("review.source-label")
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 160, alignment: .leading)
        .glassEffect(in: .rect(cornerRadius: 24))
    }

    private func ratings(for card: ReviewCard) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))], alignment: .leading, spacing: 10) {
            ForEach(ReviewRating.allCases) { rating in
                Button {
                    Task { await grade(card, as: rating) }
                } label: {
                    VStack(spacing: 4) {
                        Text(rating.title).font(.headline)
                        Text(intervalLabel(rating.interval(after: card.intervalSeconds)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.glass)
                .disabled(grading)
                .accessibilityIdentifier("review.rating.\(rating.rawValue)")
            }
        }
    }

    private func intervalLabel(_ seconds: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        return formatter.string(from: TimeInterval(seconds)) ?? ""
    }

    private func loadCard() async {
        loading = true
        defer { loading = false }
        showingAnswer = false
        do { card = try await library.storage.nextReview(in: deck.id) }
        catch {
            card = nil
            library.error = error.localizedDescription
        }
    }

    private func grade(_ card: ReviewCard, as rating: ReviewRating) async {
        guard !grading else { return }
        grading = true
        defer { grading = false }
        do {
            nextScheduledReview = try await library.storage.grade(card, as: rating)
        } catch LearningError.reviewChanged {
            await loadCard()
            await library.refreshLearning()
            return
        } catch {
            library.error = error.localizedDescription
            return
        }
        await loadCard()
        await library.refreshLearning()
    }
}

private func nextReviewLabel(_ date: Date) -> some View {
    Text("Next review \(date, format: .dateTime.weekday().month().day().hour().minute())")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("review.next-date")
}


enum StudyIndexLanguage: String, CaseIterable, Identifiable, Sendable {
    case english, japanese, chinese
    var id: Self { self }

    static func settingsKey(for profileID: String) -> String {
        "studyWordIndex.\(profileID)"
    }

    var title: String {
        switch self {
        case .english: "English A–Z"
        case .japanese: "Japanese 五十音"
        case .chinese: "Chinese Pinyin"
        }
    }
    var keys: [String] {
        switch self {
        case .english, .chinese: Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init) + ["#"]
        case .japanese: Array("あかさたなはまやらわ").map(String.init) + ["#"]
        }
    }

    func sortKey(term: String, reading: String) -> String {
        let normalizedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
        let normalizedReading = reading.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
        let locale = Locale(identifier: "en_US_POSIX")
        switch self {
        case .english:
            return normalizedTerm.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        case .japanese:
            let candidate = [normalizedReading, normalizedTerm].first { value in
                value.range(of: #"^[\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil
            }
            guard let candidate else { return normalizedTerm }
            return (candidate.applyingTransform(.hiraganaToKatakana, reverse: true) ?? candidate)
                .folding(options: .diacriticInsensitive, locale: Locale(identifier: "ja_JP"))
        case .chinese:
            let source = normalizedReading.isEmpty ? normalizedTerm : normalizedReading
            let latin = source.applyingTransform(.mandarinToLatin, reverse: false) ?? source
            return latin.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        }
    }

    func section(for key: String) -> String {
        guard let first = key.first else { return "#" }
        if self == .japanese {
            let rows = ["あぁいぃうぅえぇおぉ", "かがきぎくぐけげこご", "さざしじすずせぜそぞ",
                        "ただちぢつっづてでとど", "なにぬねの", "はばぱひびぴふぶぷへべぺほぼぽ",
                        "まみむめも", "やゃゆゅよょ", "らりるれろ", "わゎゐゑをん"]
            return rows.first { $0.contains(first) }?.first.map(String.init) ?? "#"
        }
        let letter = String(first).uppercased(with: Locale(identifier: "en_US_POSIX"))
        guard letter.utf8.count == 1, let ascii = letter.utf8.first, (65...90).contains(ascii) else { return "#" }
        return letter
    }
}

struct IndexedStudyWord: Identifiable, Sendable {
    let id: Int64
    let term: String
    let reading: String
    let dictionary: String
}

@MainActor
private struct StudyWordList: View {
    let library: LibraryModel
    let deck: LearningDeck
    private struct LoadKey: Equatable {
        let language: StudyIndexLanguage
        let revision: Int
    }

    @AppStorage private var language: StudyIndexLanguage
    @State private var groups: [String: [IndexedStudyWord]] = [:]
    @State private var displayedLanguage: StudyIndexLanguage?
    @State private var failed = false
    @State private var currentSection: String?

    init(library: LibraryModel, deck: LearningDeck) {
        self.library = library
        self.deck = deck
        _language = AppStorage(wrappedValue: StudyIndexLanguage.english, StudyIndexLanguage.settingsKey(
            for: library.activeProfile?.id ?? LocalLibrary.defaultLearningProfile
        ))
    }

    var body: some View {
        let load = LoadKey(language: language, revision: library.vocabularyRevision)
        ScrollViewReader { scroller in
            wordList(using: scroller)
        }
        .navigationTitle("Words")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                StudyIndexLanguageMenu(language: $language)
            }
        }
        .task(id: load) { await loadWords(for: load.language) }
    }

    private func wordList(using scroller: ScrollViewProxy) -> some View {
        let loading = displayedLanguage != language
        let visibleGroups: [String: [IndexedStudyWord]] = loading ? [:] : groups
        let keys = language.keys
        let available = keys.filter { visibleGroups[$0] != nil }

        return HStack(spacing: 0) {
            StudyWordScrollContent(groups: visibleGroups, sections: available, loading: loading, failed: failed)
            if !available.isEmpty {
                StudyWordIndexRail(keys: keys, available: available, currentSection: currentSection) { key in
                    guard currentSection != key else { return }
                    currentSection = key
                    scroller.scrollTo(key, anchor: .top)
                }
            }
        }
        .onChange(of: language) { _, _ in
            currentSection = nil
            if let first = available.first { scroller.scrollTo(first, anchor: .top) }
        }
    }

    private func loadWords(for indexLanguage: StudyIndexLanguage) async {
        let storage = library.storage
        do {
            let words = try await storage.indexedWords(in: deck.id)
            try Task.checkCancellation()
            let worker = Task.detached(priority: .userInitiated) {
                try Self.groupedWords(words, language: indexLanguage)
            }
            let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, storage === library.storage, language == indexLanguage else { return }
            groups = result
            failed = false
        } catch {
            guard !Task.isCancelled, storage === library.storage, language == indexLanguage else { return }
            groups = [:]
            failed = true
        }
        displayedLanguage = indexLanguage
    }

    private nonisolated static func groupedWords(_ words: [IndexedStudyWord], language: StudyIndexLanguage)
    throws -> [String: [IndexedStudyWord]] {
        let keyed = try words.map {
            try Task.checkCancellation()
            return (word: $0, key: language.sortKey(term: $0.term, reading: $0.reading))
        }
        let sorted = keyed.sorted { lhs, rhs in
            lhs.key == rhs.key ? lhs.word.id < rhs.word.id : lhs.key < rhs.key
        }
        return Dictionary(grouping: sorted, by: { language.section(for: $0.key) }).mapValues { $0.map { $0.word } }
    }
}

private struct StudyIndexLanguageMenu: View {
    @Binding var language: StudyIndexLanguage

    var body: some View {
        Menu {
            Picker("Index language", selection: $language) {
                ForEach(StudyIndexLanguage.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            Label("Index language", systemImage: "textformat")
        }
        .accessibilityValue(language.title)
        .accessibilityIdentifier("learning.index-language")
    }
}

private struct StudyWordScrollContent: View {
    let groups: [String: [IndexedStudyWord]]
    let sections: [String]
    let loading: Bool
    let failed: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(sections, id: \.self) { key in
                    let words: [IndexedStudyWord] = groups[key] ?? []
                    Section {
                        ForEach(words) { word in
                            StudyWordRow(word: word)
                            Divider()
                        }
                    } header: {
                        StudyWordSectionHeader(key: key)
                    }
                    .id(key)
                }
            }
            .padding(.leading, 16)
        }
        .overlay { status }
    }

    @ViewBuilder
    private var status: some View {
        if loading {
            ProgressView("Loading words…")
        } else if failed {
            ContentUnavailableView("Words unavailable", systemImage: "exclamationmark.circle")
        } else if groups.isEmpty {
            ContentUnavailableView("No saved words", systemImage: "bookmark")
        }
    }
}

private struct StudyWordRow: View {
    let word: IndexedStudyWord

    private var showsReading: Bool { !word.reading.isEmpty && word.reading != word.term }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: word.term).font(.headline)
            if showsReading {
                Text(verbatim: word.reading).foregroundStyle(.secondary)
            }
            Text(verbatim: word.dictionary).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("learning.word")
    }
}

private struct StudyWordSectionHeader: View {
    let key: String

    var body: some View {
        Text(verbatim: key)
            .font(.subheadline.bold())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .background(.background)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("learning.section.\(key)")
    }
}

private struct StudyWordIndexRail: View {
    let keys: [String]
    let available: [String]
    let currentSection: String?
    let select: (String) -> Void

    var body: some View {
        GeometryReader { frame in
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    Text(verbatim: key)
                        .font(.caption2.bold())
                        .minimumScaleFactor(0.55)
                        .foregroundStyle(available.contains(key) ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                selectNearest(to: value.location.y, height: frame.size.height)
            })
        }
        .frame(width: 38)
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Word index")
        .accessibilityValue(currentSection ?? available.first ?? "")
        .accessibilityHint("Adjust to jump to the next or previous group of words")
        .accessibilityIdentifier("learning.word-index")
        .accessibilityAdjustableAction { direction in
            let current = currentSection.flatMap { available.firstIndex(of: $0) } ?? 0
            switch direction {
            case .increment: if current + 1 < available.count { select(available[current + 1]) }
            case .decrement: if current > 0 { select(available[current - 1]) }
            @unknown default: break
            }
        }
    }

    private func selectNearest(to y: CGFloat, height: CGFloat) {
        guard height > 0 else { return }
        let fraction = max(0, min(0.999, y / height))
        let position = Int(fraction * CGFloat(keys.count))
        let nearest = available.min { lhs, rhs in
            abs((keys.firstIndex(of: lhs) ?? 0) - position) < abs((keys.firstIndex(of: rhs) ?? 0) - position)
        }
        if let nearest { select(nearest) }
    }
}
