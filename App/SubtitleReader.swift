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

    func openFile(_ url: URL) throws {
        let file = try ReaderFile(url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw MediaReaderError.invalidFile }
        replaceVideo(url, name: url.lastPathComponent, file: file)
    }

    func openRemote(_ url: URL) {
        replaceVideo(url, name: url.host ?? "HTTPS video", file: nil)
    }

    func openTranscriptMode() {
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        file = nil
        hasVideo = false
        videoName = nil
        issue = nil
        updateTime(0)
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
        subtitleName = name
        updateTime(player.currentTime().seconds)
    }

    func clearTrack() {
        track = nil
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
    private enum SourcePrompt: String, Identifiable {
        case direct, youtube
        var id: Self { self }
        var title: String { self == .direct ? "Open HTTPS Video" : "YouTube Link" }
    }

    private enum ImportKind { case video, subtitles }

    let library: LibraryModel
    let isActive: Bool
    let testFixtures: Bool
    @State private var playback = SubtitlePlayback()
    @State private var youtube: URL?
    @State private var input = ""
    @State private var sourcePrompt: SourcePrompt?
    @State private var importing = false
    @State private var importKind = ImportKind.video
    @State private var importingTrack = false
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
                } else if let youtube {
                    Link(destination: youtube) { Label("Open in YouTube", systemImage: "arrow.up.right.square") }
                        .accessibilityIdentifier("video.open-youtube")
                    Text("YouTube plays in its app or website. Imported text is a separate transcript.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("video.unsynchronized")
                    #if DEBUG
                    if testFixtures {
                        Button("Import test transcript", action: loadFixtureSubtitles)
                            .accessibilityIdentifier("video.test-transcript")
                    }
                    #endif
                } else {
                    Text("Open a video or read an imported transcript.")
                        .foregroundStyle(.secondary)
                }

                if !playback.hasVideo && youtube == nil {
                    Button("Choose local video", systemImage: "folder") { choose(.video) }
                    #if DEBUG
                    if testFixtures {
                        Button("Open test video and subtitles", action: loadFixture)
                            .accessibilityIdentifier("video.test-open")
                    }
                    #endif
                }
                Button("Import subtitles or transcript", systemImage: "captions.bubble") { choose(.subtitles) }
                    .accessibilityIdentifier("video.import-subtitles")
                    .disabled(importingTrack)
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
                                    MediaWords(text: cue.text, statuses: statuses, lookup: lookUp)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Current subtitles")
                        .accessibilityIdentifier("video.current-subtitles")
                    } else if youtube == nil {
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
                                Button("Seek to \(cue.timeLabel)") { playback.seek(to: cue) }
                                    .font(.caption)
                                    .accessibilityIdentifier("video.seek.\(cue.id)")
                            } else {
                                Text(cue.timeLabel).font(.caption).foregroundStyle(.secondary)
                            }
                            MediaWords(text: cue.text, statuses: statuses, lookup: lookUp)
                        }
                        Divider()
                    }
                }
            }
            .padding()
        }
        .modifier(MediaLookupOverlay(library: library, isActive: isActive))
        .navigationTitle("Video & Subtitles")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Video sources", systemImage: "ellipsis.circle") {
                    Button("Choose local video", systemImage: "folder") { choose(.video) }
                    Button("Open HTTPS Video", systemImage: "link") { show(.direct) }
                    Button("YouTube Link", systemImage: "arrow.up.right.square") { show(.youtube) }
                }
                .accessibilityIdentifier("video.sources")
                .disabled(importingTrack)
            }
        }
        .onAppear { playback.monitor() }
        .onDisappear {
            playback.stopMonitoring()
            importTask?.cancel()
        }
        .task(id: library.vocabularyRevision) {
            if let next = await MediaVocabularySnapshot.load(from: library), !Task.isCancelled {
                vocabulary = next
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: permittedTypes) { result in
            do {
                let url = try result.get()
                if importKind == .video { try openVideo(url) } else { importSubtitles(url) }
            } catch { self.error = error.localizedDescription }
        }
        .sheet(item: $sourcePrompt) { prompt in
            NavigationStack {
                Form {
                    TextField("Address", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("video.source-address")
                    if prompt == .youtube {
                        Text("Playback opens on YouTube. Import a subtitle or transcript file to look up its words.")
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(prompt.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { sourcePrompt = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(prompt == .direct ? "Open" : "Use link") { openURL(for: prompt) }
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

    private func show(_ prompt: SourcePrompt) {
        input = ""
        sourcePrompt = prompt
    }

    private func openURL(for prompt: SourcePrompt) {
        do {
            let replacing = playback.hasVideo || youtube != nil
            switch prompt {
            case .direct:
                let url = try ReaderMediaURL.https(input)
                youtube = nil
                playback.openRemote(url)
            case .youtube:
                let url = try ReaderMediaURL.youtube(input)
                playback.openTranscriptMode()
                youtube = url
            }
            if replacing { playback.clearTrack() }
            sourcePrompt = nil
            library.lookup(nil)
        } catch { self.error = error.localizedDescription }
    }

    private func openVideo(_ url: URL) throws {
        let replacing = playback.hasVideo || youtube != nil
        try playback.openFile(url)
        if replacing { playback.clearTrack() }
        youtube = nil
        library.lookup(nil)
    }

    private func importSubtitles(_ url: URL) {
        guard !importingTrack else { return }
        importingTrack = true
        importTask = Task {
            defer { importingTrack = false }
            let worker = Task.detached(priority: .userInitiated) {
                let file = try ReaderFile(url)
                return try SubtitleTrack(data: file.read(upTo: SubtitleTrack.maxBytes),
                                         plainTranscript: url.pathExtension.lowercased() == "txt")
            }
            do {
                let track = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                playback.setTrack(track, name: url.lastPathComponent)
                library.lookup(nil)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func lookUp(_ request: LookupRequest) {
        playback.pause()
        library.lookup(request)
    }

    #if DEBUG
    private func loadFixture() {
        guard let video = Bundle.main.url(forResource: "TestSubtitleVideo", withExtension: "mp4") else { return }
        do {
            try openVideo(video)
            loadFixtureSubtitles()
        } catch { self.error = error.localizedDescription }
    }

    private func loadFixtureSubtitles() {
        guard let subtitles = Bundle.main.url(forResource: "TestSubtitleTrack", withExtension: "vtt") else { return }
        importSubtitles(subtitles)
    }
    #endif
}
