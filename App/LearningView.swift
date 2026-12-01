import Foundation
import SwiftUI

@MainActor
struct LearningView: View {
    let library: LibraryModel
    let isActive: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewDeck: LearningDeck?
    @State private var showsNewDeck = false
    @State private var deckName = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                if let overview = library.learning, let selected = overview.selectedDeck {
                    VStack(alignment: .leading, spacing: 20) {
                        reviewSummary(selected)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Decks").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            ForEach(overview.decks) { deck in
                                deckRow(deck, selected: deck.id == selected.id)
                            }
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
                ToolbarItem(placement: .primaryAction) {
                    Button("New deck", systemImage: "plus") {
                        deckName = ""
                        showsNewDeck = true
                    }
                    .disabled(library.learning == nil || library.changingDeck)
                    .accessibilityIdentifier("learning.new-deck")
                }
            }
            .alert("New deck", isPresented: $showsNewDeck) {
                TextField("Deck name", text: $deckName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = deckName
                    Task { await library.createDeck(name) }
                }
            }
            .navigationDestination(item: $reviewDeck) { deck in
                ReviewView(deck: deck, library: library)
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

    private func reviewSummary(_ deck: LearningDeck) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: deck.name).font(.title2.bold())
                .accessibilityIdentifier("learning.selected-deck")
            Text("\(deck.dueCount) due").font(.largeTitle.bold()).monospacedDigit()
                .accessibilityIdentifier("learning.due")
            if deck.cardCount == 0 {
                Text("Save a word from the browser to start reviewing.")
                    .foregroundStyle(.secondary)
            } else if let next = deck.nextReview, deck.dueCount == 0 {
                nextReviewLabel(next)
            }
            if deck.dueCount > 0 {
                Button("Review now", systemImage: "play.fill") { reviewDeck = deck }
                    .buttonStyle(.glassProminent)
                    .disabled(library.changingDeck)
                    .accessibilityIdentifier("learning.start-review")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(in: .rect(cornerRadius: 24))
    }

    private func deckRow(_ deck: LearningDeck, selected: Bool) -> some View {
        Button {
            Task { await library.selectDeck(deck.id) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: deck.name).font(.headline)
                    Text("\(deck.cardCount) cards · \(deck.dueCount) due")
                        .font(.subheadline).foregroundStyle(.secondary)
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
        .accessibilityValue("\(deck.cardCount) cards, \(deck.dueCount) due")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("learning.deck.\(deck.name)")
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
