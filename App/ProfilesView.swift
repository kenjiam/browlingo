import SwiftUI

@MainActor
struct SettingsView<InstalledDictionaries: View>: View {
    let library: LibraryModel
    let dictionaries: InstalledDictionaries
    let importDictionary: () -> Void

    var body: some View {
        List {
            if let active = library.activeProfile {
                activeProfileSection(active)
                dictionarySection(active)
                ProfileSearchSettings(active: active, library: library)
                Section("Learning") {
                    ProfileWordIndexPicker(profileID: active.id)
                        .id(active.id)
                }
                ReaderDirectionSettings()
                Section("Translation") {
                    NavigationLink("Translation Settings") { WebTranslationSettingsView(library: library) }
                        .accessibilityIdentifier("settings.translation")
                    if library.suggestedTranslationDownload != nil {
                        Text("Apple language data is available to download.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Shared on this device") {
                    NavigationLink {
                        dictionaries
                    } label: {
                        Label("Installed Dictionaries", systemImage: "books.vertical")
                    }
                    .accessibilityIdentifier("settings.dictionaries")
                    NavigationLink {
                        LanguagePacksView(library: library)
                    } label: {
                        Label("Language packs", systemImage: "shippingbox")
                    }
                    .accessibilityIdentifier("profile.language-packs")
                }
            } else {
                ProgressView("Loading profiles…")
            }
        }
        .listStyle(.insetGrouped)
        .disabled(library.profileControlsDisabled)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func activeProfileSection(_ active: StudyProfile) -> some View {
        Section {
            HStack(spacing: 12) {
                Text("Current Profile")
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                profileSelectionMenu(active)
            }
            NavigationLink("Manage Profiles") { ManageProfilesView(library: library) }
                .accessibilityIdentifier("settings.profiles")
        } header: {
            Text("Profile")
                .accessibilityIdentifier("settings.profile-section")
        }
    }

    private func profileSelectionMenu(_ active: StudyProfile) -> some View {
        Menu {
            ForEach(library.profiles) { profile in
                Button {
                    Task { await library.selectProfile(profile.id) }
                } label: {
                    if profile.id == active.id {
                        Label {
                            Text(verbatim: profile.name)
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        Text(verbatim: profile.name)
                    }
                }
                .accessibilityAddTraits(profile.id == active.id ? .isSelected : [])
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: active.name)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .accessibilityLabel("Current Profile")
        .accessibilityValue(Text(verbatim: active.name))
        .accessibilityIdentifier("profile.active")
    }

    private func dictionarySection(_ active: StudyProfile) -> some View {
        Section("Dictionary lookup") {
            Button("Import Dictionary…", systemImage: "square.and.arrow.down", action: importDictionary)
                .accessibilityIdentifier("settings.import-dictionary")
            NavigationLink {
                ProfileDictionarySettings(library: library)
            } label: {
                Text("Dictionary assignments")
            }
            .accessibilityIdentifier("profile.dictionaries")
            NavigationLink("Study Languages") { DerivedStudyLanguagesView(library: library) }
                .accessibilityIdentifier("profile.study-languages")

            Picker("Inflected lookup", selection: Binding(
                get: { active.inflectionLanguage },
                set: { language in Task { await library.setInflectionLanguage(language) } }
            )) {
                Text("Exact matches only").tag(nil as InflectionLanguage?)
                ForEach(library.inflectionChoices) { language in
                    if library.supportsInflection(language) || active.inflectionLanguage == language {
                        if !library.supportsInflection(language) {
                            Text("\(language.title) (pack missing)").tag(Optional(language))
                        } else {
                            Text(verbatim: language.title).tag(Optional(language))
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            .accessibilityValue(inflectionValue(active.inflectionLanguage))
            .accessibilityIdentifier("profile.inflection-language")
            if let status = library.inflectedLookupStatus.label {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if case .missing = library.inflectedLookupStatus {
                NavigationLink("Download language rules") { LanguagePacksView(library: library) }
            }
            if case .unavailable = library.inflectedLookupStatus {
                Button("Prepare Index Again") { library.retryInflectionIndex() }
            }
        }
    }

    private func inflectionValue(_ language: InflectionLanguage?) -> Text {
        guard let language else { return Text("Exact matches only") }
        return library.supportsInflection(language)
            ? Text(verbatim: language.title)
            : Text("\(language.title) (pack missing)")
    }
}

@MainActor
private struct ProfileSearchSettings: View {
    let active: StudyProfile
    let library: LibraryModel

    var body: some View {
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
            NavigationLink("Search by Language") { LanguageSearchSettingsView(library: library) }
                .accessibilityIdentifier("profile.language-search")
        } header: {
            Text("Web search")
        } footer: {
            Text("Submitting keywords in Browser sends them to the selected search engine.")
        }
    }
}

@MainActor
private struct LanguageSearchSettingsView: View {
    let library: LibraryModel
    @State private var adding = false

    var body: some View {
        List {
            Section {
                if library.languageSearchCandidates.isEmpty {
                    Text("No language-specific search options.")
                        .foregroundStyle(.secondary)
                }
                ForEach(library.languageSearchCandidates) { option in
                    LanguageSearchSettingsRow(option: option, library: library)
                }
            } footer: {
                Text("Options are available to all profiles. Enabled options and result languages apply only to the current profile. If a search language is unclear or has no enabled option, Browlingo uses the profile default.")
            }
        }
        .navigationTitle("Search by Language")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Search Option", systemImage: "plus") { adding = true }
                    .accessibilityIdentifier("search.add-option")
            }
        }
        .disabled(library.profileControlsDisabled)
        .sheet(isPresented: $adding) { NewLanguageSearchView(library: library) }
    }
}

@MainActor
private struct LanguageSearchSettingsRow: View {
    let option: LanguageSearchCandidate
    let library: LibraryModel

    var body: some View {
        let enabled = option.activeSettings != nil
        Group {
            Button {
                Task { await library.setLanguageSearchCandidate(option.id, enabled: !enabled) }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: option.tag.title)
                        Text(verbatim: option.engine.title).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(option.tag.title) · \(option.engine.title)")
            .accessibilityValue(enabled ? Text("On") : Text("Off"))
            .accessibilityAddTraits(enabled ? .isSelected : [])
            .accessibilityIdentifier("search.option.\(option.tag.rawValue).\(option.engine.rawValue)")
            if let active = option.activeSettings, option.engine == .google {
                Picker("Results language", selection: Binding(
                    get: { active.language },
                    set: { language in Task { await library.setCandidateResultsLanguage(option.id, language: language) } }
                )) {
                    ForEach(SearchLanguage.allCases) { language in Text(language.title).tag(language) }
                }
                .pickerStyle(.menu)
                .accessibilityValue(Text(verbatim: active.language.title))
                .accessibilityIdentifier("search.result-language.\(option.tag.rawValue)")
            }
        }
    }
}

@MainActor
private struct NewLanguageSearchView: View {
    let library: LibraryModel
    @State private var input = ""
    @State private var engine = SearchEngine.google
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                LanguageTagField(input: $input, languages: library.studyLanguages.isEmpty ? LanguageTag.suggestions : library.studyLanguages)
                Picker("Search engine", selection: $engine) {
                    ForEach(SearchEngine.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("search.new-engine")
            }
            .navigationTitle("Add Search Option")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard let tag = LanguageTag(input) else { return }
                        let provider = engine
                        dismiss()
                        Task { await library.addLanguageSearchCandidate(tag: tag, engine: provider) }
                    }
                    .disabled(LanguageTag(input) == nil)
                    .accessibilityIdentifier("search.create-option")
                }
            }
        }
    }
}

@MainActor
private struct DerivedStudyLanguagesView: View {
    let library: LibraryModel

    var body: some View {
        List {
            Section {
                if library.studyLanguages.isEmpty {
                    Text("No study languages yet.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("profile.study-languages.empty")
                }
                ForEach(library.studyLanguages) { language in
                    LabeledContent(language.title, value: language.rawValue)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("profile.study-language.\(language.rawValue)")
                }
            } footer: {
                Text("Study languages come from the term languages of the dictionaries enabled for this profile.")
            }
        }
        .navigationTitle("Study Languages")
    }
}

@MainActor
private struct ProfileWordIndexPicker: View {
    @AppStorage private var language: StudyIndexLanguage

    init(profileID: String) {
        _language = AppStorage(wrappedValue: StudyIndexLanguage.english, StudyIndexLanguage.settingsKey(for: profileID))
    }

    var body: some View {
        Picker("Word index", selection: $language) {
            ForEach(StudyIndexLanguage.allCases) { choice in
                Text(verbatim: choice.title).tag(choice)
            }
        }
        .pickerStyle(.menu)
        .accessibilityValue(Text(verbatim: language.title))
        .accessibilityIdentifier("profile.word-index")
    }
}

@MainActor
struct ProfileDictionarySettings: View {
    let library: LibraryModel

    var body: some View {
        List {
            if let profile = library.activeProfile {
                Section {
                    if library.dictionaries.isEmpty {
                        Text("Use Import Dictionary in Settings to add a dictionary.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(library.dictionaries) { preference in
                            ProfileDictionaryRow(preference: preference, library: library)
                        }
                    }
                } header: {
                    Text("Dictionaries for \(profile.name)")
                } footer: {
                    if !library.dictionaries.isEmpty {
                        Text("Enabled dictionaries are searched from highest to lowest priority.")
                    }
                }
            }
        }
        .navigationTitle("Dictionary Assignments")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct ManageProfilesView: View {
    let library: LibraryModel
    @State private var showingNameForm = false
    @State private var name = ""
    @State private var renaming: StudyProfile?

    var body: some View {
        List(library.profiles) { profile in
            Button {
                renaming = profile
                name = profile.name
                showingNameForm = true
            } label: {
                HStack {
                    Text(verbatim: profile.name)
                    Spacer()
                    if profile.id == library.activeProfile?.id {
                        Text("Current")
                            .font(.subheadline)
                            .foregroundStyle(Color.primary)
                    }
                    Image(systemName: "pencil")
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Rename \(profile.name)")
            .accessibilityAddTraits(profile.id == library.activeProfile?.id ? .isSelected : [])
        }
        .disabled(library.profileControlsDisabled)
        .navigationTitle("Manage Profiles")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New profile", systemImage: "plus") {
                    renaming = nil
                    name = ""
                    showingNameForm = true
                }
                .accessibilityIdentifier("profile.new")
                .disabled(library.activeProfile == nil || library.profileControlsDisabled)
            }
        }
        .alert(renaming == nil ? "New profile" : "Rename profile", isPresented: $showingNameForm) {
            TextField("Profile name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button(renaming == nil ? "Create" : "Save") {
                let submittedName = name
                if let renaming {
                    Task { await library.renameProfile(renaming.id, to: submittedName) }
                } else {
                    Task { await library.createProfile(submittedName) }
                }
            }
        }
    }
}

struct DictionaryInfoLabel: View {
    let dictionary: DictionaryInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: dictionary.title).font(.headline)
            Text("\(dictionary.count) entries · \(dictionary.revision)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

@MainActor
private struct ProfileDictionaryRow: View {
    let preference: ProfileDictionary
    let library: LibraryModel

    var body: some View {
        let dictionary = preference.dictionary
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                DictionaryInfoLabel(dictionary: dictionary)
                Spacer()
                Toggle("Use \(dictionary.title)", isOn: Binding(
                    get: { preference.enabled },
                    set: { enabled in Task { await library.setDictionary(dictionary.id, enabled: enabled) } }
                ))
                .labelsHidden()
                .accessibilityIdentifier("dictionary.use.\(dictionary.title)")
            }
            DictionaryLanguageField(
                title: "Term language", declared: preference.sourceLanguage,
                assigned: preference.assignedLanguage, languages: library.studyLanguages
            ) { language in
                Task { await library.setDictionaryLanguage(dictionary.id, language: language, definitions: false) }
            }
            .accessibilityIdentifier("dictionary.language.\(dictionary.title)")
            DictionaryLanguageField(
                title: "Definition language", declared: preference.definitionLanguage,
                assigned: preference.assignedDefinitionLanguage, languages: library.studyLanguages
            ) { language in
                Task { await library.setDictionaryLanguage(dictionary.id, language: language, definitions: true) }
            }
            .accessibilityIdentifier("dictionary.definition-language.\(dictionary.title)")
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

struct LanguageTagField: View {
    @Binding var input: String
    let languages: [LanguageTag]

    var body: some View {
        TextField("Language tag", text: $input)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("language.tag")
        Menu("Choose Language") {
            ForEach(languages) { tag in
                Button(tag.title) { input = tag.rawValue }
            }
        }
        Text("Use a tag such as en, ja or zh-Hant.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

@MainActor
struct LanguageTagSheet: View {
    let title: LocalizedStringKey
    let languages: [LanguageTag]
    var deck: String? = nil
    let commit: (LanguageTag) async -> Void
    @State private var input = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let deck { LabeledContent("Deck", value: deck) }
                LanguageTagField(input: $input, languages: languages)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let tag = LanguageTag(input) else { return }
                        dismiss()
                        Task { await commit(tag) }
                    }
                    .disabled(LanguageTag(input) == nil)
                    .accessibilityIdentifier("language.save")
                }
            }
        }
    }
}

@MainActor
private struct DictionaryLanguageField: View {
    let title: LocalizedStringKey
    let declared: LanguageTag?
    let assigned: LanguageTag?
    let languages: [LanguageTag]
    let set: (LanguageTag?) -> Void
    @State private var enteringTag = false

    private var choices: [LanguageTag] {
        var seen = Set<LanguageTag>()
        return (languages + LanguageTag.suggestions + [assigned].compactMap { $0 }).filter { seen.insert($0).inserted }
    }

    var body: some View {
        if let declared {
            LabeledContent(title) { Text(verbatim: declared.title) }
                .font(.subheadline)
        } else {
            Menu {
                Button("Unspecified") { set(nil) }
                ForEach(choices) { tag in
                    Button(tag.title) { set(tag) }
                }
                Button("Other Language Tag…") { enteringTag = true }
            } label: {
                LabeledContent {
                    if let assigned { Text(verbatim: assigned.title) } else { Text("Unspecified") }
                } label: {
                    Text(title)
                }
            }
            .accessibilityLabel(Text(title))
            .accessibilityValue(assigned.map { Text(verbatim: $0.title) } ?? Text("Unspecified"))
            .sheet(isPresented: $enteringTag) {
                LanguageTagSheet(title: title, languages: choices) { tag in set(tag) }
            }
        }
    }
}
