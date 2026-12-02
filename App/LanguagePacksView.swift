import SwiftUI

@MainActor
struct LanguagePacksView: View {
    let library: LibraryModel

    var body: some View {
        List {
            Section {
                ForEach(library.sharedPackLanguages.sorted { $0.rawValue < $1.rawValue }) { language in
                    row(language)
                }
            } footer: {
                Text("Installed packs supply offline inflection rules and are shared on this device. Choose a pack for each profile in Settings.")
            }
        }
        .navigationTitle("Language packs")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Check catalog", systemImage: "arrow.clockwise") { Task { await library.checkPackCatalog() } }
                    .disabled(library.packOperation != nil || library.checkingPackCatalog)
                    .accessibilityIdentifier("pack.catalog")
            }
        }
        .task { await library.refreshPacks() }
    }

    private func row(_ language: InflectionLanguage) -> some View {
        let pack = library.installedPacks[language]
        return VStack(alignment: .leading, spacing: 10) {
            Text(language.title).font(.headline)
            if let pack {
                Text("Version \(pack.version) · Available offline")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("pack.status.\(language.rawValue)")
            } else {
                Text("Not installed").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("pack.status.\(language.rawValue)")
            }
            if library.packOperation == language {
                ProgressView().accessibilityLabel("Working on \(language.title)")
            } else {
                HStack {
                    Button(pack == nil ? "Download" : "Check and update", systemImage: pack == nil ? "arrow.down.circle" : "arrow.clockwise") {
                        Task { await library.installPack(language) }
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("pack.download.\(language.rawValue)")
                    if pack != nil {
                        Button("Remove", role: .destructive) { Task { await library.removePack(language) } }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("pack.remove.\(language.rawValue)")
                    }
                }
                .disabled(library.packOperation != nil || library.checkingPackCatalog)
            }
        }
        .padding(.vertical, 5)
    }
}
