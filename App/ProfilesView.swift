import SwiftUI

@MainActor
struct ProfilesView: View {
    let library: LibraryModel
    @State private var showingNewProfile = false
    @State private var newProfileName = ""

    var body: some View {
        NavigationStack {
            List {
                if let active = library.activeProfile {
                    Section("Study profile") {
                        Picker("Active profile", selection: Binding(
                            get: { active.id },
                            set: { id in Task { await library.selectProfile(id) } }
                        )) {
                            ForEach(library.profiles) { profile in
                                Text(verbatim: profile.name).tag(profile.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityValue(Text(verbatim: active.name))
                        .accessibilityIdentifier("profile.active")
                    }
                    Section {
                        Picker("Search engine", selection: Binding(
                            get: { active.search.engine },
                            set: { engine in
                                Task { await library.setSearch(SearchSettings(engine: engine, language: active.search.language)) }
                            }
                        )) {
                            ForEach(SearchEngine.allCases) { engine in
                                Text(engine.title).tag(engine)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityValue(Text(verbatim: active.search.engine.title))
                        .accessibilityIdentifier("profile.search-engine")

                        if active.search.engine == .google {
                            Picker("Results language", selection: Binding(
                                get: { active.search.language },
                                set: { language in
                                    Task { await library.setSearch(SearchSettings(engine: active.search.engine, language: language)) }
                                }
                            )) {
                                ForEach(SearchLanguage.allCases) { language in
                                    Text(language.title).tag(language)
                                }
                            }
                            .pickerStyle(.menu)
                            .accessibilityValue(Text(verbatim: active.search.language.title))
                            .accessibilityIdentifier("profile.results-language")
                        } else {
                            LabeledContent("Results language", value: "Provider default")
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Results language")
                                .accessibilityValue("Provider default")
                                .accessibilityIdentifier("profile.provider-language")
                        }
                    } header: {
                        Text("Web search")
                    } footer: {
                        Text("Submitting keywords in Browser sends them to the selected search engine.")
                    }
                } else {
                    ProgressView("Loading profiles…")
                }
            }
            .disabled(library.profileControlsDisabled)
            .navigationTitle("Profiles")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("New profile", systemImage: "plus") {
                        newProfileName = ""
                        showingNewProfile = true
                    }
                    .accessibilityIdentifier("profile.new")
                    .disabled(library.activeProfile == nil || library.profileControlsDisabled)
                }
            }
            .alert("New profile", isPresented: $showingNewProfile) {
                TextField("Profile name", text: $newProfileName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = newProfileName
                    Task { await library.createProfile(name) }
                }
            }
        }
    }
}

@MainActor
struct ProfileDictionaryRow: View {
    let preference: ProfileDictionary
    let library: LibraryModel

    var body: some View {
        let dictionary = preference.dictionary
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: dictionary.title).font(.headline)
                    Text("\(dictionary.count) entries · \(dictionary.revision)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Use \(dictionary.title)", isOn: Binding(
                    get: { preference.enabled },
                    set: { enabled in Task { await library.setDictionary(dictionary.id, enabled: enabled) } }
                ))
                .labelsHidden()
                .accessibilityIdentifier("dictionary.use.\(dictionary.title)")
            }
            HStack(spacing: 12) {
                priorityButton(up: true, disabled: library.dictionaries.first?.id == dictionary.id)
                priorityButton(up: false, disabled: library.dictionaries.last?.id == dictionary.id)
            }
        }
        .disabled(library.updatingDictionaries || library.changingProfile || library.importing)
    }

    private func priorityButton(up: Bool, disabled: Bool) -> some View {
        let title = preference.dictionary.title
        return Button(up ? "Move up" : "Move down", systemImage: up ? "arrow.up" : "arrow.down") {
            Task { await library.moveDictionary(preference.id, up: up) }
        }
        .buttonStyle(.borderless)
        .font(.subheadline)
        .disabled(disabled)
        .accessibilityLabel(up ? "Move \(title) up" : "Move \(title) down")
        .accessibilityIdentifier("dictionary.priority.\(up ? "up" : "down").\(title)")
    }
}
