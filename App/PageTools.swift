import Foundation
import SwiftUI

enum WordStudyStatus: String, Sendable, CaseIterable {
    case unlearned, learning, known

    init(rank: Int32) {
        switch rank {
        case 2: self = .known
        case 1: self = .learning
        default: self = .unlearned
        }
    }

    var title: String {
        switch self {
        case .unlearned: "Saved, not reviewed"
        case .learning: "Learning"
        case .known: "Known by review"
        }
    }

    var color: Color {
        switch self {
        case .unlearned: .orange
        case .learning: .blue
        case .known: .green
        }
    }

    var dash: [CGFloat] {
        switch self {
        case .unlearned: [1, 3]
        case .learning: [4, 3]
        case .known: []
        }
    }
}

struct PageVocabulary: Sendable {
    struct Entry: Equatable, Sendable {
        let term: String
        let status: WordStudyStatus
    }

    let entries: [Entry]
    let partial: Bool

    var bridgeInput: [String: [[String: String]]] {
        ["terms": entries.map { ["term": $0.term, "status": $0.status.rawValue] }]
    }
}

struct PageCoverage: Equatable, Sendable {
    let known: Int
    let total: Int
    let partial: Bool

    init?(known: Int, total: Int, partial: Bool) {
        guard (1...15_000).contains(total), (0...total).contains(known) else { return nil }
        self.known = known
        self.total = total
        self.partial = partial
    }

    var percent: String {
        (Double(known) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }
}

struct PageEstimate: Decodable, Sendable {
    struct Counts: Decodable, Sendable {
        let total: Int
        let known: Int
        let learning: Int
        let unlearned: Int
        let untracked: Int
    }

    let state: String
    let reason: String?
    let counts: Counts
    let truncated: Bool
    let difficulty: String?

    func coverage(vocabularyPartial: Bool) -> PageCoverage? {
        guard state == "ok" else { return nil }
        return PageCoverage(known: counts.known, total: counts.total, partial: truncated || vocabularyPartial)
    }
}

struct PageHighlightStatus: Decodable {
    let state: String
    let reason: String?
    let generation: Int
    let viewportRevision: Int
    let indexedRanges: Int
    let truncated: Bool
}

struct PageHighlightGeometry: Decodable {
    struct Viewport: Decodable {
        let width: Double
        let height: Double
        let scale: Double
    }

    let state: String
    let reason: String?
    let generation: Int
    let viewportRevision: Int
    let truncated: Bool
    let limited: Bool
    let viewport: Viewport?
    let rects: [[Double]]
}

struct PageHighlightMark {
    let rect: CGRect
    let status: WordStudyStatus
}

struct ReadingListEntry: Identifiable, Equatable, Sendable {
    let id: Int64
    let url: URL
    let title: String
    let savedAt: Date
    let coverage: PageCoverage?
}

struct BrowserPage: Hashable {
    let revision: Int
    let url: URL
    let title: String
}

enum PageToolsError: LocalizedError {
    case pageChanged, unavailable, invalidURL

    var errorDescription: String? {
        switch self {
        case .pageChanged: "The page changed. Try again on the current page."
        case .unavailable: "Page analysis is unavailable here."
        case .invalidURL: "Only explicit HTTP or HTTPS page addresses can be saved."
        }
    }
}

@MainActor
struct PageWordHighlights<Content: View>: View {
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
    let enabled: Bool
    let isActive: Bool
    @ViewBuilder var content: ([PageHighlightMark]) -> Content

    @Environment(\.scenePhase) private var scenePhase
    @State private var highlights: HighlightSnapshot?

    private var highlightRun: HighlightRun {
        HighlightRun(page: browser.page, profile: library.activeProfile?.id,
                     vocabularyRevision: library.vocabularyRevision,
                     enabled: enabled && isActive && scenePhase == .active && !library.changingProfile)
    }

    private var visibleHighlights: HighlightSnapshot? {
        guard let highlights, highlights.run == highlightRun, highlights.viewport == browser.viewportRevision else { return nil }
        return highlights
    }

    var body: some View {
        let run = highlightRun
        VStack(spacing: 0) {
            if enabled { PageHighlightLegend(summary: visibleHighlights?.summary ?? "Updating highlights…") }
            content(visibleHighlights?.marks ?? [])
        }
        .task(id: run) { await showHighlights(for: run) }
        .onChange(of: run.enabled) { _, enabled in
            if !enabled { browser.invalidatePageHighlightIndex() }
        }
        .onDisappear { browser.invalidatePageHighlightIndex() }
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
}

struct PageHighlightOverlay: View {
    let marks: [PageHighlightMark]

    var body: some View {
        Canvas { context, _ in
            for mark in marks {
                let rect = mark.rect
                context.fill(Path(rect), with: .color(mark.status.color.opacity(0.20)))
                let underline = Path { path in
                    path.move(to: CGPoint(x: rect.minX, y: rect.maxY - 1))
                    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 1))
                }
                context.stroke(underline, with: .color(mark.status.color),
                               style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: mark.status.dash))
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct PageHighlightLegend: View {
    let summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary)
                .font(.footnote)
                .accessibilityIdentifier("highlights.status")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { labels }
                VStack(alignment: .leading, spacing: 3) { labels }
            }
            .font(.caption2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var labels: some View {
        ForEach(WordStudyStatus.allCases, id: \.self) { status in
            HStack(spacing: 4) {
                Canvas { context, size in
                    let sample = Path { path in
                        path.move(to: CGPoint(x: 1, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width - 1, y: size.height / 2))
                    }
                    context.stroke(sample, with: .color(status.color),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: status.dash))
                }
                .frame(width: 16, height: 8)
                .accessibilityHidden(true)
                Text(status.title)
            }
        }
    }
}

struct PageAnalysisView: View {
    let estimate: PageEstimate?
    let vocabularyPartial: Bool
    let failure: String?

    var body: some View {
        List {
            if let failure {
                Text(failure)
                    .accessibilityIdentifier("analysis.unavailable")
            } else if let estimate {
                if let coverage = estimate.coverage(vocabularyPartial: vocabularyPartial) {
                    Section("Estimates") {
                        LabeledContent("Known coverage estimate", value: coverage.percent)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Known coverage estimate")
                            .accessibilityValue(coverage.percent)
                            .accessibilityIdentifier("analysis.coverage")
                        LabeledContent("Difficulty estimate", value: estimate.difficulty?.capitalized ?? "Unavailable")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Difficulty estimate")
                            .accessibilityValue(estimate.difficulty?.capitalized ?? "Unavailable")
                            .accessibilityIdentifier("analysis.difficulty")
                        if coverage.partial {
                            Text("Partial estimate. The page or profile exceeded the analysis limits.")
                                .font(.footnote)
                                .accessibilityIdentifier("analysis.partial")
                        }
                    }
                    Section("Word occurrences") {
                        LabeledContent("Total in sample", value: estimate.counts.total.formatted())
                        LabeledContent("Known by review", value: estimate.counts.known.formatted())
                        LabeledContent("Learning", value: estimate.counts.learning.formatted())
                        LabeledContent("Saved, not reviewed", value: max(0, estimate.counts.unlearned - estimate.counts.untracked).formatted())
                        LabeledContent("Not tracked", value: estimate.counts.untracked.formatted())
                            .accessibilityIdentifier("analysis.untracked")
                    }
                } else {
                    Text(estimate.state == "empty"
                         ? (estimate.truncated ? "No readable words were found within the sample limits." : "No readable words were found.")
                         : "This page does not support analysis.")
                        .accessibilityIdentifier(estimate.state == "empty" ? "analysis.empty" : "analysis.unavailable")
                }
                Section {
                    Text("Coverage is the share of readable word occurrences, including repeats, marked known by review. Untracked words may already be familiar.")
                    Text("A word counts as known when a card for it has a last rating of Good or Easy and a scheduled interval of at least seven days. Difficulty gives learning words half weight. It estimates familiarity with the text.")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else {
                ProgressView("Analyzing page…")
            }
        }
        .navigationTitle("Page Analysis")
    }
}

struct ReadingListView: View {
    let pages: [ReadingListEntry]
    let profile: String
    let open: (ReadingListEntry) -> Void
    let remove: (ReadingListEntry) -> Void

    var body: some View {
        List {
            Section("Saved in \(profile)") {
                ForEach(pages) { entry in
                    HStack {
                        Button { open(entry) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: entry.title).font(.headline)
                                Text(entry.savedAt, format: .dateTime.year().month().day())
                                    .font(.subheadline)
                                    .foregroundStyle(Color.primary)
                                Text(coverageLabel(entry))
                                    .font(.caption)
                                    .foregroundStyle(Color.primary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("reading-list.open")
                        .accessibilityLabel(entry.title)
                        .accessibilityValue("\(entry.savedAt.formatted(.dateTime.year().month().day())). \(coverageLabel(entry))")

                        Button(role: .destructive) { remove(entry) } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(entry.title)")
                        .accessibilityIdentifier("reading-list.remove")
                    }
                }
            }
        }
        .overlay {
            if pages.isEmpty {
                ContentUnavailableView("No saved pages", systemImage: "books.vertical",
                                       description: Text("Save a page from the Browser toolbar."))
            }
        }
        .navigationTitle("Reading List")
    }

    private func coverageLabel(_ entry: ReadingListEntry) -> String {
        guard let coverage = entry.coverage else { return "Coverage unavailable at save" }
        if coverage.partial { return "Partial coverage at save \(coverage.percent)" }
        return "Known coverage at save \(coverage.percent)"
    }
}
