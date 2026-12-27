import Foundation
import Observation
import SwiftUI
import WebKit

struct BrowserEntry: Identifiable, Codable, Equatable {
    let url: URL
    let title: String
    var id: URL { url }
    var name: String { title.isEmpty ? (url.host ?? url.absoluteString) : title }

    init?(url: URL, title: String) {
        guard let address = try? BrowserAddress.explicitPageURL(url.absoluteString) else { return nil }
        self.url = address
        self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
    }
}

struct BrowserTab: Identifiable, Codable {
    let id: UUID
    var page: BrowserEntry?
    var name: String { page?.name ?? "New Tab" }
}

struct BrowserArchive: Codable {
    static let tabLimit = 12
    static let entryLimit = 200
    static let byteLimit = 24 * 1024 * 1024
    var tabs: [BrowserTab] = []
    var selected: UUID?
    var history: [BrowserEntry] = []
    var bookmarks: [BrowserEntry] = []

    static func load(from file: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit else { throw CocoaError(.fileReadTooLarge) }
        var archive = try JSONDecoder().decode(Self.self, from: data)
        var tabIDs = Set<UUID>()
        archive.tabs = archive.tabs.prefix(tabLimit).compactMap { tab in
            guard tabIDs.insert(tab.id).inserted else { return nil }
            return BrowserTab(id: tab.id, page: tab.page.flatMap { BrowserEntry(url: $0.url, title: $0.title) })
        }
        archive.history = validated(archive.history)
        archive.bookmarks = validated(archive.bookmarks)
        return archive
    }

    private static func validated(_ entries: [BrowserEntry]) -> [BrowserEntry] {
        var urls = Set<URL>()
        return entries.prefix(entryLimit).compactMap { entry in
            guard let record = BrowserEntry(url: entry.url, title: entry.title), urls.insert(record.url).inserted else {
                return nil
            }
            return record
        }
    }

    func save(to file: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    mutating func record(_ entry: BrowserEntry, in tab: UUID, recordsHistory: Bool = true) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == tab }) else { return false }
        let pageChanged = tabs[index].page != entry
        if pageChanged { tabs[index].page = entry }
        guard recordsHistory else { return pageChanged }
        if !pageChanged, history.first == entry { return false }
        history.removeAll { $0.url == entry.url }
        history.insert(entry, at: 0)
        if history.count > Self.entryLimit { history.removeLast() }
        return true
    }

    mutating func updateTitle(_ entry: BrowserEntry, in tab: UUID) -> Bool {
        guard !entry.title.isEmpty,
              let index = tabs.firstIndex(where: { $0.id == tab && $0.page?.url == entry.url }) else { return false }

        var changed = false
        if tabs[index].page?.title != entry.title {
            tabs[index].page = entry
            changed = true
        }
        if let index = history.firstIndex(where: { $0.url == entry.url }), history[index].title != entry.title {
            history[index] = entry
            changed = true
        }
        return changed
    }
}

@MainActor
@Observable
final class BrowserSession {
    private(set) var archive = BrowserArchive()
    private(set) var privateTabs: [BrowserTab] = []
    private(set) var selectedID: UUID?
    private(set) var browser: BrowserController?
    var isPrivate: Bool { privateTabs.contains { $0.id == selectedID } }
    var error: String?
    var onLookup: ((LookupRequest?) -> Void)?

    @ObservationIgnored private var controllers: [UUID: BrowserController] = [:]
    @ObservationIgnored private var currentProfile: String?
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var websiteStore: WKWebsiteDataStore?
    @ObservationIgnored private var privateStore: WKWebsiteDataStore?
    @ObservationIgnored private var fixture: String?

    func configure(profile: String, file: URL, testFixture: String?, restoreFixture: Bool) {
        guard currentProfile != profile else { return }
        let starting = currentProfile == nil
        currentProfile = profile
        if let browser { browser.resetReading() }
        controllers.values.forEach { $0.stopForClosedTab() }
        controllers.removeAll()
        privateTabs = []
        privateStore = nil
        error = nil
        self.file = file
        fixture = testFixture
        if testFixture != nil { websiteStore = .nonPersistent() }
        else if let id = UUID(uuidString: profile) { websiteStore = WKWebsiteDataStore(forIdentifier: id) }
        else { websiteStore = .default() }
        do { archive = try BrowserArchive.load(from: file) }
        catch {
            archive = BrowserArchive()
            self.file = nil
            self.error = "Saved browser data could not be read. This session will stay in memory."
        }
        if archive.tabs.isEmpty { archive.tabs = [BrowserTab(id: UUID(), page: nil)] }
        let tab = archive.tabs.first { $0.id == archive.selected } ?? archive.tabs[0]
        activate(tab, privateMode: false, restore: !starting || restoreFixture || testFixture == nil)
        #if DEBUG
        if starting, !restoreFixture, let testFixture { browser?.openTestPage(named: testFixture) }
        #endif
    }

    func select(_ tab: BrowserTab, privateMode: Bool) {
        guard (privateMode ? privateTabs : archive.tabs).contains(where: { $0.id == tab.id }) else { return }
        activate(tab, privateMode: privateMode)
        if !privateMode { persist() }
    }

    func addTab(privateMode: Bool) {
        guard (privateMode ? privateTabs : archive.tabs).count < BrowserArchive.tabLimit else { return }
        let tab = BrowserTab(id: UUID(), page: nil)
        if privateMode { privateTabs.append(tab) } else { archive.tabs.append(tab) }
        activate(tab, privateMode: privateMode)
        if !privateMode { persist() }
    }

    func close(_ tab: BrowserTab, privateMode: Bool) {
        let tabs = privateMode ? privateTabs : archive.tabs
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let wasActive = selectedID == tab.id
        controllers[tab.id]?.stopForClosedTab()
        controllers[tab.id] = nil
        if privateMode {
            privateTabs.remove(at: index)
            if privateTabs.isEmpty { privateStore = nil }
            if wasActive {
                if !privateTabs.isEmpty {
                    activate(privateTabs[min(index, privateTabs.count - 1)], privateMode: true)
                } else if let normal = archive.tabs.first(where: { $0.id == archive.selected }) ?? archive.tabs.first {
                    activate(normal, privateMode: false)
                }
            }
        } else {
            archive.tabs.remove(at: index)
            if archive.tabs.isEmpty { archive.tabs = [BrowserTab(id: UUID(), page: nil)] }
            let replacement = archive.tabs[min(index, archive.tabs.count - 1)]
            if archive.selected == tab.id { archive.selected = replacement.id }
            if wasActive { activate(replacement, privateMode: false) }
            persist()
        }
    }

    func toggleBookmark(_ entry: BrowserEntry) {
        guard !isPrivate else { return }
        if let index = archive.bookmarks.firstIndex(where: { $0.url == entry.url }) {
            archive.bookmarks.remove(at: index)
        } else {
            guard archive.bookmarks.count < BrowserArchive.entryLimit else {
                error = "Remove a bookmark before adding another."
                return
            }
            archive.bookmarks.insert(entry, at: 0)
        }
        persist()
    }

    func clearHistory() {
        guard !isPrivate else { return }
        archive.history = []
        persist()
    }

    private func activate(_ tab: BrowserTab, privateMode: Bool, restore: Bool = true) {
        let changed = selectedID != tab.id || browser == nil
        if changed {
            browser?.resetReading()
            browser?.invalidatePageHighlightIndex()
        }
        selectedID = tab.id
        if !privateMode { archive.selected = tab.id }
        if let controller = controllers[tab.id] {
            browser = controller
            return
        }
        if privateMode, privateStore == nil { privateStore = .nonPersistent() }
        let store = privateMode ? privateStore : websiteStore
        let controller = BrowserController(websiteDataStore: store, privateTab: privateMode)
        controllers[tab.id] = controller
        browser = controller
        controller.onLookup = { [weak self] request in
            guard let self, self.selectedID == tab.id else { return }
            self.onLookup?(request)
        }
        controller.onPageChange = { [weak self] entry, recordsHistory in
            self?.updatePage(entry, in: tab.id, privateMode: privateMode, recordsHistory: recordsHistory)
        }
        controller.onPageTitleChange = { [weak self] entry in
            self?.updateTitle(entry, in: tab.id, privateMode: privateMode)
        }
        #if DEBUG
        if let fixture { controller.registerTestPage(named: fixture) }
        #endif
        if restore, let page = tab.page { try? controller.restoreTab(page.url) }
    }

    private func updatePage(_ entry: BrowserEntry, in tab: UUID, privateMode: Bool, recordsHistory: Bool) {
        guard controllers[tab] != nil else { return }
        if privateMode {
            if let index = privateTabs.firstIndex(where: { $0.id == tab }) { privateTabs[index].page = entry }
        } else if archive.record(entry, in: tab, recordsHistory: recordsHistory) {
            persist()
        }
    }

    private func updateTitle(_ entry: BrowserEntry, in tab: UUID, privateMode: Bool) {
        guard controllers[tab] != nil else { return }
        if privateMode {
            if let index = privateTabs.firstIndex(where: { $0.id == tab && $0.page?.url == entry.url }),
               privateTabs[index].page?.title != entry.title {
                privateTabs[index].page = entry
            }
        } else if archive.updateTitle(entry, in: tab) {
            persist()
        }
    }

    private func persist() {
        guard let file else { return }
        do { try archive.save(to: file) }
        catch { self.error = "Browser changes could not be saved on this device." }
    }
}

@MainActor
struct BrowserTabsView: View {
    let session: BrowserSession
    let done: () -> Void

    var body: some View {
        List {
            Section("Tabs") {
                rows(session.archive.tabs, privateMode: false)
                Button("New Tab", systemImage: "plus") {
                    session.addTab(privateMode: false)
                    done()
                }
                .disabled(session.archive.tabs.count >= BrowserArchive.tabLimit)
                .accessibilityIdentifier("browser.new-tab")
            }
            Section {
                rows(session.privateTabs, privateMode: true)
                Button("New Private Tab", systemImage: "lock.shield") {
                    session.addTab(privateMode: true)
                    done()
                }
                .disabled(session.privateTabs.count >= BrowserArchive.tabLimit)
                .accessibilityIdentifier("browser.new-private-tab")
            } header: {
                Text("Private Tabs")
            } footer: {
                Text("Private tabs and their website data are cleared when you close the last private tab or leave this profile.")
            }
        }
        .navigationTitle("Tabs")
    }

    private func rows(_ tabs: [BrowserTab], privateMode: Bool) -> some View {
        ForEach(tabs) { tab in
            HStack {
                Button {
                    session.select(tab, privateMode: privateMode)
                    done()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: tab.name)
                        if let host = tab.page?.url.host { Text(verbatim: host).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(session.selectedID == tab.id ? .isSelected : [])
                Button {
                    session.close(tab, privateMode: privateMode)
                } label: {
                    Image(systemName: "xmark.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close \(tab.name)")
                .accessibilityIdentifier(privateMode ? "browser.close-private-tab" : "browser.close-normal-tab")
            }
            .buttonStyle(.borderless)
        }
    }
}

@MainActor
struct BrowserEntriesView: View {
    let title: String
    let entries: [BrowserEntry]
    let open: (BrowserEntry) -> Void
    var remove: ((BrowserEntry) -> Void)? = nil
    var clear: (() -> Void)? = nil
    @State private var confirmingClear = false

    var body: some View {
        List(entries) { entry in
            Button {
                open(entry)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.name)
                    Text(verbatim: entry.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel(entry.name)
            .accessibilityValue(entry.url.host ?? "")
            .swipeActions {
                if let remove {
                    Button("Remove", systemImage: "trash", role: .destructive) { remove(entry) }
                }
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("No \(title.lowercased())", systemImage: remove == nil ? "clock" : "bookmarks")
            }
        }
        .navigationTitle(title)
        .toolbar {
            if clear != nil, !entries.isEmpty {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear History", role: .destructive) { confirmingClear = true }
                }
            }
        }
        .confirmationDialog("Clear this profile's browsing history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { clear?() }
        }
    }
}
