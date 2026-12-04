import Foundation
import Observation
import SwiftUI
import Translation

enum InlineTranslationDisplay: String, CaseIterable, Codable, Identifiable, Sendable {
    case parallel, translationOnly

    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .parallel: "Original and Translation"
        case .translationOnly: "Translation Only"
        }
    }
}

enum WebTranslationScope: String, Sendable {
    case page, selection

    var title: LocalizedStringKey {
        switch self {
        case .page: "Translate Page"
        case .selection: "Translate Selection"
        }
    }
}

struct WebTranslationPreferences: Codable, Equatable, Sendable {
    var pageDisplay: InlineTranslationDisplay = .parallel
    var selectionDisplay: InlineTranslationDisplay = .parallel
    var studyTargets: [String: String] = [:]
    var otherTarget: String?

    var hasAutomaticTargets: Bool { !studyTargets.isEmpty || otherTarget != nil }

    func target(for source: LanguageTag, studyLanguages: [LanguageTag]) -> LanguageTag? {
        var study = studyLanguages.first { $0 == source }
        if study == nil, source.rawValue != source.primary {
            // Fill missing script/region subtags without changing any stored language tags.
            let maximalSource = Locale.Language(identifier: source.rawValue).maximalIdentifier
            study = studyLanguages.lazy.filter { tag in
                tag.primary == source.primary && tag.rawValue != tag.primary &&
                    Locale.Language(identifier: tag.rawValue).maximalIdentifier == maximalSource
            }.min { $0.rawValue < $1.rawValue }
        }
        if let study = study ?? studyLanguages.first(where: { $0.rawValue == source.primary }) {
            return studyTargets[study.rawValue].flatMap { LanguageTag($0) }
        }
        return otherTarget.flatMap { LanguageTag($0) }
    }

    func display(for scope: WebTranslationScope) -> InlineTranslationDisplay {
        scope == .page ? pageDisplay : selectionDisplay
    }
}

struct WebTranslationSegment: Codable, Equatable, Sendable {
    let id: Int
    let text: String
}

struct WebTranslationCapture: Decodable, Sendable {
    let state: String
    let sample: String?
    let context: String?
    let language: String?
    let segments: [WebTranslationSegment]?
}

struct WebTranslationResult: Decodable, Sendable {
    let count: Int
    let partial: Bool
    let changed: Bool?
}

struct TranslationPair: Equatable, Hashable, Sendable {
    let source: LanguageTag
    let target: LanguageTag

    var from: Locale.Language { Locale.Language(identifier: source.rawValue) }
    var to: Locale.Language { Locale.Language(identifier: target.rawValue) }

    func status() async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: from, to: to)
    }
}

enum WebTranslationIssue: LocalizedError {
    case unavailable, noSelection, empty, alreadyTranslated, unknownLanguage, unsupported, changed

    var errorDescription: String? {
        let key: String.LocalizationValue
        switch self {
        case .unavailable: key = "This page cannot be translated."
        case .noSelection: key = "Select text on the page before translating a selection."
        case .empty: key = "There is no readable text to translate here."
        case .alreadyTranslated: key = "Restore the original before starting another translation."
        case .unknownLanguage: key = "Browlingo could not identify the source language."
        case .unsupported: key = "Apple Translation does not support this language pair."
        case .changed: key = "The page changed before translation finished."
        }
        return String(localized: key)
    }
}

enum OnDeviceWebTranslator {
    static func targetChoices(history: [LanguageTag], fixture: Bool) async -> [LanguageTag] {
        let system = Locale.preferredLanguages.first.flatMap { LanguageTag($0) }
        let app = Bundle.main.preferredLocalizations.first.flatMap { LanguageTag($0) }
        let candidates = Set(history + [system, app].compactMap { $0 })
        #if DEBUG
        if fixture { return candidates.sorted { $0.rawValue < $1.rawValue } }
        #endif
        let supported = await LanguageAvailability().supportedLanguages
        let identifiers = Set(supported.map(\.minimalIdentifier))
        return candidates.filter { tag in
            let language = Locale.Language(identifier: tag.rawValue)
            return identifiers.contains(language.minimalIdentifier)
                || identifiers.contains(tag.primary) && !tag.rawValue.hasPrefix("zh-")
        }.sorted { $0.rawValue < $1.rawValue }
    }

    static func translate(_ segments: [WebTranslationSegment], pair: TranslationPair,
                          fixture: Bool) async throws -> [WebTranslationSegment] {
        guard !segments.isEmpty else { return [] }
        #if DEBUG
        if fixture {
            try await Task.sleep(for: .milliseconds(160))
            return segments.map { WebTranslationSegment(id: $0.id, text: "[Fixture \(pair.target.rawValue)] \($0.text)") }
        }
        #endif
        let session = TranslationSession(installedSource: pair.from, target: pair.to)
        var translated: [WebTranslationSegment] = []
        // Keep a single request bounded and preserve IDs even if Apple returns responses out of order.
        for offset in stride(from: 0, to: segments.count, by: 32) {
            try Task.checkCancellation()
            let slice = segments[offset..<min(offset + 32, segments.count)]
            let requests = slice.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id)) }
            let responses = try await session.translations(from: requests)
            translated += responses.compactMap { response in
                guard let id = response.clientIdentifier.flatMap(Int.init) else { return nil }
                return WebTranslationSegment(id: id, text: response.targetText)
            }
        }
        return translated
    }
}

@MainActor
@Observable
final class BrowserTranslation {
    enum Status: Equatable {
        case translating, download(TranslationPair), translated(count: Int, partial: Bool)
        case stale(message: String?), restoreRequired, message(String)
    }

    struct Context: Equatable {
        let profile: String?
        let page: Int?
        let url: URL?
        let reading: Bool
        let preferences: WebTranslationPreferences
    }

    private struct Job {
        let token: String
        let page: BrowserPage
        let profile: String
        let scope: WebTranslationScope
        let style: InlineTranslationDisplay
        let capture: [WebTranslationSegment]
        let pair: TranslationPair
    }

    private(set) var hasTranslation = false
    private(set) var pagePair: TranslationPair?
    private var requestStatus: Status?
    private var pageIsStale = false
    private var visibleToken: String?
    private var token: String?
    private var waiting: Job?
    private var context: Context?

    var status: Status? {
        guard pageIsStale else { return requestStatus }
        switch requestStatus {
        case .translating?, .download?: return requestStatus
        case .message(let message)?: return .stale(message: message)
        default: return .stale(message: nil)
        }
    }

    func reset(in browser: BrowserController) {
        token = nil
        waiting = nil
        requestStatus = nil
        pageIsStale = false
        hasTranslation = false
        pagePair = nil
        visibleToken = nil
        browser.clearTranslation()
    }

    func synchronize(_ value: Context, in browser: BrowserController, library: LibraryModel) async {
        guard value != context else { return }
        reset(in: browser)
        context = value
        guard value.reading, value.page != nil, library.translationPreferences.hasAutomaticTargets else { return }
        await start(.page, target: nil, in: browser, library: library)
    }

    func refresh(in browser: BrowserController, library: LibraryModel) async {
        guard let pagePair, status != .translating else { return }
        await start(.page, target: pagePair.target, refreshing: pagePair, in: browser, library: library)
    }

    func pageChanged(_ changedToken: String?) {
        guard let changedToken, pagePair != nil, visibleToken == changedToken else { return }
        pageIsStale = true
    }

    func start(_ scope: WebTranslationScope, target: LanguageTag?, refreshing pairToRefresh: TranslationPair? = nil,
               in browser: BrowserController, library: LibraryModel) async {
        guard browser.mode == .reading, let page = browser.page, let profile = library.activeProfile?.id else { return }
        let request = UUID().uuidString
        token = request
        waiting = nil
        requestStatus = nil
        do {
            let automaticSource: LanguageTag?
            let destination: LanguageTag
            if let target {
                destination = target
                automaticSource = nil
            } else {
                let preview = try await browser.sampleTranslationPage(page)
                guard current(request, page: page, profile: profile, in: browser, library: library),
                      let source = Self.sourceLanguage(capture: preview, allowMetadata: false, fixture: library.fixtureTranslation),
                      let target = library.translationPreferences.target(for: source, studyLanguages: library.studyLanguages)
                else { return }
                automaticSource = source
                destination = target
            }
            let capture = try await browser.captureTranslation(scope, token: request, page: page, refreshing: pairToRefresh != nil)
            guard current(request, page: page, profile: profile, in: browser, library: library) else { return }
            guard capture.state == "ready", let segments = capture.segments, pairToRefresh != nil || !segments.isEmpty else {
                if target != nil {
                    switch capture.state {
                    case "no-selection": throw WebTranslationIssue.noSelection
                    case "already-translated":
                        requestStatus = .restoreRequired
                        return
                    case "empty": throw WebTranslationIssue.empty
                    default: throw WebTranslationIssue.unavailable
                    }
                }
                return
            }
            let recognized = pairToRefresh?.source ?? automaticSource
                ?? Self.sourceLanguage(capture: capture, allowMetadata: target != nil, fixture: library.fixtureTranslation)
            guard let source = recognized else {
                if target != nil { throw WebTranslationIssue.unknownLanguage }
                return
            }
            let preferences = library.translationPreferences
            let pair = TranslationPair(source: source, target: destination)
            let job = Job(token: request, page: page, profile: profile, scope: scope,
                          style: preferences.display(for: scope), capture: segments, pair: pair)
            if !library.fixtureTranslation {
                switch await pair.status() {
                case .installed: break
                case .supported:
                    guard current(request, page: page, profile: profile, in: browser, library: library) else { return }
                    waiting = job
                    requestStatus = .download(pair)
                    return
                default:
                    if target != nil { throw WebTranslationIssue.unsupported }
                    return
                }
            }
            await perform(job, in: browser, library: library)
        } catch {
            if current(request, page: page, profile: profile, in: browser, library: library) {
                requestStatus = .message(error.localizedDescription)
            }
        }
    }

    func retry(in browser: BrowserController, library: LibraryModel) async {
        guard let job = waiting, current(job.token, page: job.page, profile: job.profile, in: browser, library: library),
              await job.pair.status() == .installed else { return }
        waiting = nil
        await perform(job, in: browser, library: library)
    }

    private func perform(_ job: Job, in browser: BrowserController, library: LibraryModel) async {
        guard current(job.token, page: job.page, profile: job.profile, in: browser, library: library) else { return }
        requestStatus = .translating
        do {
            let results = try await OnDeviceWebTranslator.translate(job.capture, pair: job.pair, fixture: library.fixtureTranslation)
            guard current(job.token, page: job.page, profile: job.profile, in: browser, library: library) else { return }
            let applied = try await browser.applyTranslation(results, token: job.token, style: job.style,
                                                             target: job.pair.target, page: job.page)
            guard current(job.token, page: job.page, profile: job.profile, in: browser, library: library) else { return }
            guard applied.count > 0 else { throw WebTranslationIssue.changed }
            hasTranslation = true
            pagePair = job.scope == .page ? job.pair : nil
            visibleToken = job.token
            pageIsStale = pagePair != nil && (applied.changed == true || browser.translationChangedToken == job.token)
            requestStatus = .translated(count: applied.count, partial: applied.partial)
        } catch {
            if current(job.token, page: job.page, profile: job.profile, in: browser, library: library) {
                requestStatus = .message(error.localizedDescription)
            }
        }
    }

    private func current(_ request: String, page: BrowserPage, profile: String,
                         in browser: BrowserController, library: LibraryModel) -> Bool {
        !Task.isCancelled && token == request && browser.mode == .reading &&
            library.activeProfile?.id == profile && browser.isCurrent(page)
    }

    static func sourceLanguage(capture: WebTranslationCapture, allowMetadata: Bool, fixture: Bool) -> LanguageTag? {
        #if DEBUG
        if fixture { return capture.language.flatMap { LanguageTag($0) } ?? LanguageTag("en") }
        #endif
        let text = capture.sample ?? ""
        if text.count >= 36, let tag = SearchLanguageDetection.recognize(text) { return tag }
        if let context = capture.context, context.count >= 36, let tag = SearchLanguageDetection.recognize(context) { return tag }
        return allowMetadata ? capture.language.flatMap { LanguageTag($0) } : nil
    }
}

@MainActor
struct TranslationPreparationView: View {
    let pair: TranslationPair
    let onReady: () -> Void
    @State private var session: TranslationSession.Configuration?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Download Apple language data for \(pair.source.title) and \(pair.target.title) to translate on this device.")
                .font(.footnote)
            HStack {
                Button("Download Language Data") {
                    working = true
                    message = nil
                    if session == nil { session = .init(source: pair.from, target: pair.to) }
                    else { session?.invalidate() }
                }
                .disabled(working)
                Button("Check Again") {
                    Task {
                        if await pair.status() == .installed { onReady() }
                        else { message = String(localized: "Language data is not ready yet.") }
                    }
                }
                .disabled(working)
            }
            if working { ProgressView() }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .translationTask(session) { active in
            do {
                try await active.prepareTranslation()
                guard !Task.isCancelled else { return }
                if await pair.status() == .installed { onReady() }
                else { message = String(localized: "Check again after the system finishes downloading.") }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
            working = false
        }
    }
}

@MainActor
struct WebTranslationSettingsView: View {
    let library: LibraryModel
    @State private var targets: [LanguageTag] = []

    var body: some View {
        List {
            Section("Inline Display") {
                displayPicker("Page Translation", selection: display(\.pageDisplay))
                    .accessibilityIdentifier("translation.page-display")
                displayPicker("Selection Translation", selection: display(\.selectionDisplay))
                    .accessibilityIdentifier("translation.selection-display")
            }
            Section {
                ForEach(library.studyLanguages) { source in
                    targetPicker(Text(verbatim: source.title), source: source,
                                 saved: library.translationPreferences.studyTargets[source.rawValue])
                        .accessibilityIdentifier("translation.automatic.\(source.rawValue)")
                }
                targetPicker(Text("Other Languages"), source: nil, saved: library.translationPreferences.otherTarget)
                    .accessibilityIdentifier("translation.automatic.other")
            } header: {
                Text("Automatically Translate Pages")
            } footer: {
                Text("Automatic translation applies in Reading Mode when Browlingo can identify a page’s language.")
            }
            if let pair = library.suggestedTranslationDownload {
                Section {
                    TranslationPreparationView(pair: pair) { library.suggestedTranslationDownload = nil }
                    Button("Dismiss Suggestion") { library.suggestedTranslationDownload = nil }
                } header: {
                    Text("Suggested Language Data")
                }
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(library.profileControlsDisabled)
        .task { targets = await library.translationTargets() }
    }

    private func display(_ key: WritableKeyPath<WebTranslationPreferences, InlineTranslationDisplay>) -> Binding<InlineTranslationDisplay> {
        Binding(get: { library.translationPreferences[keyPath: key] }, set: { value in
            var settings = library.translationPreferences
            settings[keyPath: key] = value
            Task { await library.setTranslationPreferences(settings) }
        })
    }

    private func displayPicker(_ title: LocalizedStringKey, selection: Binding<InlineTranslationDisplay>) -> some View {
        Picker(title, selection: selection) {
            ForEach(InlineTranslationDisplay.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .accessibilityValue(Text(selection.wrappedValue.title))
    }

    private func targetPicker(_ label: Text, source: LanguageTag?, saved: String?) -> some View {
        let picker = Binding<String?>(get: { saved }, set: { target in
            var preferences = library.translationPreferences
            if let source { preferences.studyTargets[source.rawValue] = target }
            else { preferences.otherTarget = target }
            Task { await library.setTranslationPreferences(preferences) }
        })
        let choices = targets.filter { candidate in
            guard let source else { return true }
            return Locale.Language(identifier: candidate.rawValue).minimalIdentifier
                != Locale.Language(identifier: source.rawValue).minimalIdentifier
        }
        return Picker(selection: picker) {
            Text("Off").tag(nil as String?)
            ForEach(choices) { Text(verbatim: $0.title).tag(Optional($0.rawValue)) }
            if let saved, !choices.contains(where: { $0.rawValue == saved }) {
                Text(verbatim: saved).tag(Optional(saved))
            }
        } label: { label }
        .pickerStyle(.menu)
        .accessibilityValue(saved.flatMap { LanguageTag($0) }.map { Text(verbatim: $0.title) } ?? Text("Off"))
    }
}

@MainActor
struct WebTranslationTargetView: View {
    let scope: WebTranslationScope
    let library: LibraryModel
    let choose: (LanguageTag) -> Void
    @State private var targets: [LanguageTag] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading {
                ProgressView()
            } else if targets.isEmpty {
                Text("No supported translation languages are available.")
            }
            ForEach(targets) { target in
                Button(target.title) { choose(target) }
                    .accessibilityIdentifier("translation.target.\(target.rawValue)")
            }
        }
        .navigationTitle(scope.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            targets = await library.translationTargets()
            loading = false
        }
    }
}
