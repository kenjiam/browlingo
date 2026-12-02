import AVKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

private final class PlaybackObservation {
    let player: AVPlayer
    var periodic: Any?
    var rate: NSKeyValueObservation?

    init(player: AVPlayer) { self.player = player }

    deinit {
        if let periodic { player.removeTimeObserver(periodic) }
    }
}

@MainActor
@Observable
private final class SubtitlePlayback {
    let player = AVPlayer()
    private(set) var hasVideo = false
    private(set) var playing = false
    private(set) var activeCues: [SubtitleCue] = []
    private(set) var videoName: String?
    private(set) var subtitleName: String?
    private(set) var track: SubtitleTrack?
    private(set) var trackID = UUID()
    private(set) var issue: String?
    @ObservationIgnored private var time: Double = 0
    @ObservationIgnored private var observation: PlaybackObservation?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var file: ReaderFile?

    func monitor() {
        guard observation == nil else { return }
        let observer = PlaybackObservation(player: player)
        observer.periodic = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 8), queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.observation != nil else { return }
                self.updateTime(self.player.currentTime().seconds)
            }
        }
        observer.rate = player.observe(\.rate, options: [.new, .initial]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.observation != nil else { return }
                self.playing = self.player.rate != 0
            }
        }
        observation = observer
    }

    func stopMonitoring() {
        player.pause()
        observation = nil
        playing = false
    }

    func openFile(_ file: ReaderFile) {
        replaceVideo(file.url, name: file.url.lastPathComponent, file: file)
    }

    func openRemote(_ url: URL) {
        replaceVideo(url, name: url.host ?? "HTTPS video", file: nil)
    }

    private func replaceVideo(_ url: URL, name: String, file: ReaderFile?) {
        player.pause()
        itemObservation = nil
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        self.file = file
        issue = nil
        hasVideo = true
        videoName = name
        updateTime(0)
        itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor in
                guard let self, self.player.currentItem === item, failed else { return }
                self.issue = "This source could not be played. Use a compatible file or direct HTTPS video address."
            }
        }
    }

    func setTrack(_ track: SubtitleTrack, name: String) {
        self.track = track
        trackID = UUID()
        subtitleName = name
        updateTime(player.currentTime().seconds)
    }

    func clearTrack() {
        track = nil
        trackID = UUID()
        subtitleName = nil
        activeCues = []
    }

    func togglePlayback() {
        if player.rate != 0 {
            player.pause()
        } else {
            if let duration = player.currentItem?.duration.seconds, duration.isFinite, time >= duration {
                player.seek(to: .zero)
            }
            player.play()
        }
    }

    func pause() { player.pause() }

    func seek(to cue: SubtitleCue) {
        guard let item = player.currentItem, hasVideo, let start = cue.start else { return }
        let position = CMTime(value: Int64(start), timescale: 1_000)
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.updateTime(self.player.currentTime().seconds)
            }
        }
    }

    private func updateTime(_ value: Double) {
        time = value.isFinite ? value : 0
        let next = hasVideo ? (track?.active(at: time) ?? []) : []
        if activeCues != next { activeCues = next }
    }
}

@MainActor
struct SubtitleReader: View {
    private enum ImportKind { case video, subtitles }

    let library: LibraryModel
    let catalog: ReaderLibrary
    let isActive: Bool
    let testFixtures: Bool
    var initialEntry: ReaderLibraryEntry?
    @State private var playback = SubtitlePlayback()
    @State private var currentVideoID: UUID?
    @State private var currentTrackBookmark: Data?
    @State private var attemptedReopen = false
    @State private var input = ""
    @State private var showingAddress = false
    @State private var importing = false
    @State private var importKind = ImportKind.video
    @State private var importingTrack = false
    @State private var openingVideo = false
    @State private var importTask: Task<Void, Never>?
    @State private var error: String?
    @State private var vocabulary: MediaVocabularySnapshot?

    private var statuses: [String: WordStudyStatus] {
        guard let vocabulary, vocabulary.profileID == library.activeProfile?.id else { return [:] }
        return vocabulary.statuses
    }

    private var permittedTypes: [UTType] {
        switch importKind {
        case .video: [.movie, .video]
        case .subtitles:
            [UTType(filenameExtension: "vtt") ?? .data, UTType(filenameExtension: "srt") ?? .data, .plainText]
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if playback.hasVideo {
                    VideoPlayer(player: playback.player)
                        .frame(height: 206)
                        .accessibilityIdentifier("video.player")
                    HStack {
                        Text(verbatim: playback.videoName ?? "")
                            .font(.subheadline).lineLimit(1)
                        Spacer()
                        Button(playback.playing ? "Pause video" : "Play video",
                               systemImage: playback.playing ? "pause.fill" : "play.fill", action: playback.togglePlayback)
                            .accessibilityIdentifier("video.play")
                    }
                    if let issue = playback.issue { Text(issue).foregroundStyle(.secondary) }
                } else {
                    Text("Open a video or read an imported transcript.")
                        .foregroundStyle(.secondary)
                }

                if openingVideo { ProgressView("Opening video…") }
                if !playback.hasVideo {
                    Button("Choose local video", systemImage: "folder") { choose(.video) }.disabled(openingVideo)
                    #if DEBUG
                    if testFixtures {
                        Button("Open test video and subtitles", action: loadFixture)
                            .accessibilityIdentifier("video.test-open")
                        Button("Import test transcript", action: loadFixtureSubtitles)
                            .accessibilityIdentifier("video.test-transcript")
                    }
                    #endif
                }
                Button("Import subtitles or transcript", systemImage: "captions.bubble") { choose(.subtitles) }
                    .accessibilityIdentifier("video.import-subtitles")
                    .disabled(importingTrack || openingVideo)
                if importingTrack { ProgressView("Reading subtitle file") }
                if let track = playback.track {
                    Text(verbatim: playback.subtitleName ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if playback.hasVideo && track.cues.first?.start != nil {
                        Group {
                            if playback.activeCues.isEmpty {
                                Text("No subtitle at this time").foregroundStyle(.secondary)
                            } else {
                                ForEach(playback.activeCues) { cue in
                                    cueWords(cue, current: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Current subtitles")
                        .accessibilityIdentifier("video.current-subtitles")
                    } else {
                        Text("Transcript without playback synchronization")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if track.skipped > 0 {
                        Text("Skipped \(track.skipped) unreadable subtitle blocks.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Transcript").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(track.cues) { cue in
                        VStack(alignment: .leading, spacing: 4) {
                            if playback.hasVideo, cue.start != nil {
                                Button("Seek to \(cue.timeLabel)") {
                                    library.lookup(nil)
                                    playback.seek(to: cue)
                                }
                                    .font(.caption)
                                    .accessibilityIdentifier("video.seek.\(cue.id)")
                            } else {
                                Text(cue.timeLabel).font(.caption).foregroundStyle(.secondary)
                            }
                            cueWords(cue)
                        }
                        Divider()
                    }
                }
            }
            .padding()
        }
        .modifier(MediaLookupOverlay(library: library, isActive: isActive))
        .onChange(of: playback.activeCues.map(\.id)) { _, cues in
            guard isActive, let source = library.popup?.request.dictionaryInput?.source,
                  source.documentID == playback.trackID.uuidString,
                  source.unitID.hasPrefix("current:"),
                  !cues.contains(where: { source.unitID == "current:\($0)" }) else { return }
            library.lookup(nil)
        }
        .navigationTitle("Video & Subtitles")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Video sources", systemImage: "ellipsis.circle") {
                    Button("Choose local video", systemImage: "folder") { choose(.video) }
                    Button("Open HTTPS Video", systemImage: "link") {
                        input = ""
                        showingAddress = true
                    }
                }
                .accessibilityIdentifier("video.sources")
                .disabled(importingTrack || openingVideo)
            }
        }
        .onAppear { playback.monitor() }
        .onDisappear {
            if isActive { library.lookup(nil) }
            playback.stopMonitoring()
            importTask?.cancel()
        }
        .task {
            guard !attemptedReopen, let initialEntry else { return }
            attemptedReopen = true
            do {
                let url = try PublicationResume.resolve(initialEntry.source, allowStale: true)
                if initialEntry.kind == .video { openVideo(url, entry: initialEntry) }
                else { importSubtitles(url, entry: initialEntry) }
            } catch { self.error = MediaReaderError.unavailable.localizedDescription }
        }
        .task(id: library.vocabularyRevision) {
            if let next = await MediaVocabularySnapshot.load(from: library), !Task.isCancelled {
                vocabulary = next
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: permittedTypes) { result in
            do {
                let url = try result.get()
                if importKind == .video { openVideo(url) } else { importSubtitles(url) }
            } catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $showingAddress) {
            NavigationStack {
                Form {
                    TextField("Address", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("video.source-address")
                }
                .navigationTitle("Open HTTPS Video")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingAddress = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Open", action: openURL)
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .alert("Video & Subtitles", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("OK", role: .cancel) { error = nil }
                } message: { Text(error ?? "") }
            }
        }
        .alert("Video & Subtitles", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func choose(_ kind: ImportKind) {
        importKind = kind
        importing = true
    }

    private func openURL() {
        do {
            let url = try ReaderMediaURL.https(input)
            let replacing = playback.hasVideo
            playback.openRemote(url)
            currentVideoID = nil
            if replacing {
                playback.clearTrack()
                currentTrackBookmark = nil
            }
            showingAddress = false
            library.lookup(nil)
        } catch { self.error = error.localizedDescription }
    }

    private func openVideo(_ url: URL, entry: ReaderLibraryEntry? = nil, fixtureTrack: URL? = nil) {
        guard !openingVideo, !importingTrack else { return }
        openingVideo = true
        importTask = Task {
            defer { openingVideo = false }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    let file = try ReaderFile(url)
                    try file.coordinated { local in
                        guard try local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw MediaReaderError.invalidFile
                        }
                    }
                    return file
                }
                let file = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard try await AVURLAsset(url: file.url).load(.isPlayable) else { throw MediaReaderError.invalidFile }
                try Task.checkCancellation()
                let previousTrack = playback.hasVideo ? nil : currentTrackBookmark
                let opened: ReaderLibraryEntry?
                if let entry {
                    catalog.opened(entry)
                    opened = entry
                } else {
                    do {
                        let bookmark = try PublicationResume.bookmark(for: url)
                        opened = catalog.open(.video, title: url.lastPathComponent, source: bookmark)
                    } catch {
                        opened = nil
                        self.error = error.localizedDescription
                    }
                }
                if playback.hasVideo {
                    playback.clearTrack()
                    currentTrackBookmark = nil
                }
                playback.openFile(file)
                currentVideoID = opened?.id
                library.lookup(nil)
                if let fixtureTrack {
                    openingVideo = false
                    importSubtitles(fixtureTrack)
                } else if let companion = opened?.companion {
                    openingVideo = false
                    importSubtitles(try PublicationResume.resolve(companion, allowStale: true))
                } else if let id = opened?.id, let previousTrack {
                    catalog.update(id) { $0.companion = previousTrack }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = entry == nil ? error.localizedDescription
                    : "\(MediaReaderError.unavailable.localizedDescription) \(error.localizedDescription)"
            }
        }
    }

    private func importSubtitles(_ url: URL, entry: ReaderLibraryEntry? = nil) {
        guard !importingTrack, !openingVideo else { return }
        importingTrack = true
        importTask = Task {
            defer { importingTrack = false }
            let worker = Task.detached(priority: .userInitiated) {
                let file = try ReaderFile(url)
                let track = try SubtitleTrack(data: file.read(upTo: SubtitleTrack.maxBytes),
                                              plainTranscript: url.pathExtension.lowercased() == "txt")
                return (track, Result { try PublicationResume.bookmark(for: url) })
            }
            do {
                let (track, bookmark) = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                playback.setTrack(track, name: url.lastPathComponent)
                library.lookup(nil)
                currentTrackBookmark = nil
                let source = try bookmark.get()
                currentTrackBookmark = source
                if let entry {
                    catalog.opened(entry)
                } else if let currentVideoID {
                    catalog.update(currentVideoID) { $0.companion = source }
                } else {
                    catalog.open(.subtitles, title: url.lastPathComponent, source: source)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = entry == nil ? error.localizedDescription
                    : "\(MediaReaderError.unavailable.localizedDescription) \(error.localizedDescription)"
            }
        }
    }

    private func cueWords(_ cue: SubtitleCue, current: Bool = false) -> some View {
        let scope = current ? "current:" : "transcript:"
        return MediaWords(text: cue.text, statuses: statuses, kind: .subtitles,
                          documentID: playback.trackID.uuidString, unitID: scope + String(cue.id),
                          selection: library.popup?.selection, lookup: lookUp)
    }

    private func lookUp(_ request: LookupRequest) {
        playback.pause()
        library.lookup(request)
    }

    #if DEBUG
    private func loadFixture() {
        guard let video = Bundle.main.url(forResource: "TestSubtitleVideo", withExtension: "mp4"),
              let track = Bundle.main.url(forResource: "TestSubtitleTrack", withExtension: "vtt") else { return }
        openVideo(video, fixtureTrack: track)
    }

    private func loadFixtureSubtitles() {
        guard let subtitles = Bundle.main.url(forResource: "TestSubtitleTrack", withExtension: "vtt") else { return }
        importSubtitles(subtitles)
    }
    #endif
}
