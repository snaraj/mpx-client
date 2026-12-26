import SwiftUI
import Observation
#if os(iOS)
import AVFoundation
#endif

/// Foreground player for one explicit, preauthorized observer. No local
/// checkpoint, control grant, speculative selection or implicit fallback.
@MainActor @Observable
final class ListenerPlayer {
    enum Phase: String {
        case idle = "Disconnected", browsing = "Searching", results = "Choose a recording"
        case preparing = "Checking recording", buffering = "Buffering", playing = "Playing"
        case paused = "Paused", ended = "Finished", stopped = "Stopped"
        case failed = "Stream unavailable. Select the source again."
    }
    private let output: any ListenerOutput
    private var channel: (any ListenerChannel)?
    private var catalog: ListenerCatalog?
    private(set) var generation = UUID()
    #if os(iOS)
    @ObservationIgnored private var disruptions: AudioDisruptions?
    #endif
    private var playback = UUID()
    private(set) var phase = Phase.idle
    private(set) var rows: [ListenerRow] = []
    private(set) var stream: ListenerStream?
    private(set) var position: Double = 0
    private(set) var route: String?
    private(set) var label = ""
    private(set) var queryIssue = false
    var active: Bool { phase == .playing || phase == .buffering }
    var connected: Bool { channel != nil }

    init(output: any ListenerOutput = Output()) { self.output = output }

    // The source chooser must first release any previous local or remote
    // output. Only a newly authorized channel can start another session.
    func connect(_ source: any ListenerChannel, label: String) async {
        stop()
        let key = generation
        self.label = label
        channel = source
        #if os(iOS)
        disruptions = AudioDisruptions { [weak self] change in
            guard let self, self.generation == key else { return }
            self.receive(change)
        }
        #endif
        source.onRetire { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == key else { return }
                self.stop(.failed)
            }
        }
        await search("", source: key)
    }

    func search(_ query: String, source key: UUID) async {
        guard generation == key, let source = channel, phase == .results || phase == .stopped else { return }
        queryIssue = !ListenerCatalog.accepts(query)
        guard !queryIssue else { return }
        phase = .browsing
        rows = []
        do {
            let (catalog, page) = try await ListenerWorker().run { [catalog] in
                let current = try catalog ?? ListenerCatalog(channel: source)
                return (current, try current.search(query))
            }
            guard generation == key else { return }
            guard source.active, !Task.isCancelled else { stop(.failed); return }
            self.catalog = catalog
            rows = page
            phase = .results
        } catch {
            if generation == key { stop(.failed) }
        }
    }

    func select(_ row: ListenerRow) async {
        guard phase == .results, let catalog, row.playable,
              rows.contains(where: { $0.id == row.id }) else { return }
        let key = generation
        phase = .preparing
        rows = []
        self.catalog = nil
        do {
            let recording = try await ListenerWorker().run { try catalog.prepare(row) }
            guard generation == key else { return }
            guard recording.active, !Task.isCancelled else { stop(.failed); return }
            let stream = try await recording.open()
            guard generation == key else { return }
            guard recording.active, !Task.isCancelled else { stop(.failed); return }
            self.stream = stream
            play()
        } catch {
            if generation == key { stop(.failed) }
        }
    }

    func sample() {
        guard let stream else { return }
        guard stream.recording.active else { stop(.failed); return }
        if phase == .playing, let value = output.position, value.isFinite {
            position = min(stream.format.seconds, max(0, value))
        }
    }

    func play() {
        guard let stream, phase == .preparing || phase == .paused || phase == .ended else { return }
        guard stream.recording.active else { stop(.failed); return }
        if position >= stream.format.seconds { position = 0 }
        let key = UUID()
        playback = key
        phase = .buffering
        output.play(stream: stream, seconds: position) { [weak self] event in
            guard let self, self.playback == key else { return }
            guard stream.recording.active else { self.stop(.failed); return }
            switch event {
            case .started(let route):
                self.route = route
                self.phase = .playing
            case .ended:
                self.playback = UUID()
                self.route = nil
                self.position = stream.format.seconds
                self.phase = .ended
                self.releaseSession()
            case .failed: self.stop(.failed)
            }
        }
    }

    func pause() {
        guard active else { return }
        sample()
        guard active else { return }
        playback = UUID()
        phase = .paused
        route = nil
        output.stop(discardGraph: false)
        releaseSession()
    }

    func seek(_ seconds: Double, selection: UUID) {
        guard let stream, selection == stream.recording.row.id, seconds.isFinite else { return }
        let resume = active
        pause()
        guard self.stream?.recording === stream.recording, stream.recording.active else { return }
        position = min(stream.format.lastFrameSeconds, max(0, seconds))
        phase = .paused
        if resume { play() }
    }

    func stop() { stop(.stopped) }

    func receive(_ change: Player.AudioChange) {
        guard connected, change != .interruptionEnded else { return }
        stop(.stopped, discardGraph: change == .servicesLost || change == .servicesReset)
    }

    private func stop(_ reason: Phase, discardGraph: Bool = false) {
        let old = channel
        let playing = active
        generation = UUID()
        playback = UUID()
        #if os(iOS)
        disruptions = nil
        #endif
        channel = nil
        stream = nil
        catalog = nil
        rows = []
        phase = reason
        route = nil
        position = 0
        queryIssue = false
        label = ""
        old?.cancel()
        if playing {
            output.stop(discardGraph: discardGraph)
            if !discardGraph { releaseSession() }
        }
    }

    private func releaseSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// A source host presents this screen only for an explicit grant.
/// Closing the screen ends the grant, even during a pending probe.
struct ListenerShelf: View {
    let player: ListenerPlayer
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("MPX").font(.largeTitle.bold())
                if player.connected { Text(player.label).font(.title2) }
                Text(player.phase.rawValue).foregroundStyle(citrus)
                if player.phase == .results {
                    ListenerSearch(player: player, source: player.generation).id(player.generation)
                    if player.queryIssue { Text("Use up to 256 characters on one line.") }
                    if player.rows.isEmpty { Text("No matching recordings.") }
                    if player.rows.count == ListenerCatalog.pageSize {
                        Text("Showing the first 32 matches. Refine your search for more.")
                    }
                    ForEach(player.rows) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.title).font(.headline)
                            Text([row.artist, row.album].filter { !$0.isEmpty }.joined(separator: " · "))
                            if row.playable {
                                Button("Play") { Task { await player.select(row) } }
                                    .accessibilityLabel("Play \(row.title), \(row.artist)")
                                    .frame(minHeight: 44)
                            } else { Text("Unsupported format · \(row.mime)").foregroundStyle(citrus) }
                        }
                        Divider()
                    }
                }
                if let stream = player.stream {
                    let row = stream.recording.row
                    Text(row.title).font(.title.bold())
                    Text(row.artist)
                    Text(stream.format.summary)
                    if let route = player.route { Text(route).font(.caption) }
                    Text("\(clock(player.position)) / \(clock(stream.format.seconds))").monospacedDigit()
                    let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                    layout {
                        Button("Back 10 s") { player.seek(player.position - 10, selection: row.id) }
                        Button(player.active ? "Pause" : "Play") {
                            if player.active { player.pause() } else { player.play() }
                        }
                        Button("Forward 10 s") { player.seek(player.position + 10, selection: row.id) }
                    }.buttonStyle(.bordered).controlSize(.large)
                }
                if player.connected {
                    Button("Stop and disconnect") { player.stop() }.frame(minHeight: 44)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }.foregroundStyle(paper).tint(citrus).background(ink.ignoresSafeArea()).preferredColorScheme(.dark)
            .onDisappear { player.stop() }
            .onChange(of: scene) { if scene != .active { player.stop() } }
            .task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    player.sample()
                }
            }
    }

}

private struct ListenerSearch: View {
    let player: ListenerPlayer
    let source: UUID
    @ViewState private var query = ""

    var body: some View {
        HStack {
            TextField("Search the server", text: $query).onSubmit { search() }
            Button("Search") { search() }
        }
    }

    private func search() {
        let text = query
        Task { await player.search(text, source: source) }
    }
}
