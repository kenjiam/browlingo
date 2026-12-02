import Foundation
import SwiftUI

struct LearningTextFile: Identifiable {
    let id = UUID()
    let name: String
    let document: StudyTextImport
}

@MainActor
struct LearningTextImportView: View {
    let file: LearningTextFile
    let library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var deckID: Int64?
    @State private var mapping: StudyTextImport.Mapping
    @State private var preview: StudyTextImport.Preview?
    @State private var importing = false
    @State private var result: String?
    @State private var error: String?

    init(file: LearningTextFile, library: LibraryModel, selectedDeckID: Int64?) {
        self.file = file
        self.library = library
        let decks = library.learning?.decks.filter { $0.language != nil } ?? []
        _deckID = State(initialValue: decks.first { $0.id == selectedDeckID }?.id ?? decks.first?.id)
        _mapping = State(initialValue: file.document.suggestedMapping)
    }

    private var decks: [LearningDeck] { library.learning?.decks.filter { $0.language != nil } ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination") {
                    if decks.isEmpty {
                        Text("Create a deck or assign a front language to an existing deck in Learning.")
                    } else {
                        Picker("Deck", selection: $deckID) {
                            ForEach(decks) { deck in
                                Text("\(deck.name) · \(deck.language?.title ?? "")").tag(Optional(deck.id))
                            }
                        }
                        .accessibilityIdentifier("text-import.deck")
                    }
                }
                Section("Study fields") {
                    Picker("Word", selection: $mapping.word) {
                        ForEach(file.document.columns, id: \.self) { columnLabel($0).tag($0) }
                    }
                    Picker("Definition", selection: $mapping.definition) {
                        ForEach(file.document.columns, id: \.self) { columnLabel($0).tag($0) }
                    }
                    Picker("Original sentence", selection: $mapping.sentence) {
                        Text("None").tag(nil as Int?)
                        ForEach(file.document.columns, id: \.self) { columnLabel($0).tag(Optional($0)) }
                    }
                    .accessibilityIdentifier("text-import.sentence")
                }
                .pickerStyle(.menu)
                Section {
                    Text(verbatim: file.name).font(.subheadline).foregroundStyle(.secondary)
                    if let preview {
                        Text("\(preview.notes.count) ready · \(preview.issues.count) skipped")
                            .accessibilityIdentifier("text-import.counts")
                        if preview.notes.isEmpty {
                            Text("Choose fields that contain at least one word and definition.")
                        }
                        ForEach(Array(preview.notes.prefix(2).enumerated()), id: \.offset) { _, note in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: note.word).font(.headline).lineLimit(2)
                                Text(verbatim: note.definition).lineLimit(3)
                                if !note.sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(verbatim: note.sentence).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                        ForEach(preview.issues.prefix(3)) { issue in
                            switch issue.reason {
                            case .quotes: Text("Line \(issue.line): malformed quoting.")
                            case .missingRequiredText: Text("Line \(issue.line): missing word or definition.")
                            }
                        }
                    } else {
                        Text("Choose a different column for each study field.")
                    }
                } header: {
                    Text("Preview")
                }
                Section("What comes across") {
                    Text("New cards are due now. Browlingo skips matching GUIDs in this deck. When a GUID is empty or absent, it skips exact matches of the mapped text from earlier imports into this deck.")
                    if let guid = file.document.metadata[.guid] {
                        Text("GUIDs from column \(guid + 1) are used only to spot repeats.")
                    }
                    ForEach(StudyTextImport.Metadata.allCases.filter { $0 != .guid }, id: \.self) { kind in
                        if let column = file.document.metadata[kind] {
                            Text("Column \(column + 1): \(kind.title) is excluded.")
                        }
                    }
                    if file.document.ignoredHeaderCount > 0 {
                        Text("\(file.document.ignoredHeaderCount) other leading comments or directives ignored.")
                    }
                    if file.document.html { Text("Declared HTML is converted to plain text.") }
                    Text("Only mapped fields are saved. Deck packages, media and schedules are excluded.")
                }
            }
            .disabled(importing)
            .onChange(of: mapping, initial: true) { _, value in preview = file.document.preview(value) }
            .navigationTitle("Import Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(importing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        if let preview, let deckID { confirm(preview, to: deckID) }
                    }
                    .disabled(importing || preview?.notes.isEmpty != false || !decks.contains { $0.id == deckID })
                    .accessibilityIdentifier("text-import.confirm")
                }
            }
            .interactiveDismissDisabled(importing)
            .alert("Text Import", isPresented: Binding(
                get: { result != nil || error != nil },
                set: { if !$0 { result = nil; error = nil } }
            )) {
                if result != nil {
                    Button("Done") { dismiss() }
                } else {
                    Button("OK", role: .cancel) {}
                }
            } message: {
                Text(result ?? error ?? "")
            }
        }
    }

    private func columnLabel(_ column: Int) -> Text {
        let number = column + 1
        if let sample = file.document.sample(for: column) {
            let snippet = sample.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(30)
            if !snippet.isEmpty { return Text("Column \(number) · \(String(snippet))") }
        }
        return Text("Column \(number)")
    }

    private func confirm(_ preview: StudyTextImport.Preview, to deckID: Int64) {
        importing = true
        Task {
            defer { importing = false }
            do {
                let count = try await library.importStudyText(preview, to: deckID)
                result = String(localized: "\(count) imported · \(preview.notes.count - count) already in the deck")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
