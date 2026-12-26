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
        case failed = "Session ended. Results may be incomplete. Select the source again."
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
    private(set) var page: ListenerPage?
    var rows: [ListenerRow] { page?.rows ?? [] }
    private(set) var stream: ListenerStream?
    private(set) var position: Double = 0
    private(set) var route: String?
    private(set) var label = ""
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
        await load(.search(""), source: key, displayed: nil)
    }

    func load(_ action: ListenerPageRequest, source key: UUID, displayed: UUID?) async {
        guard generation == key, let source = channel, phase == .results || phase == .stopped,
              displayed == page?.id else { return }
        switch action {
        case .search(let query):
            guard ListenerCatalog.accepts(query) else { return }
        case .next(let origin), .previous(let origin), .first(let origin):
            guard origin.id == displayed else { return }
        }
        phase = .browsing
        page = nil
        do {
            let (current, result) = try await withTaskCancellationHandler {
                try await ListenerWorker().run { [catalog] in
                    let current = try catalog ?? ListenerCatalog(channel: source)
                    return (current, try current.load(action))
                }
            } onCancel: { source.cancel() }
            guard generation == key else { return }
            guard source.active, !Task.isCancelled else { stop(.failed); return }
            catalog = current
            page = result
            phase = .results
        } catch {
            if generation == key { stop(.failed) }
        }
    }

    func select(_ row: ListenerRow) async {
        guard !Task.isCancelled, phase == .results, let catalog, let source = channel, row.playable,
              rows.contains(where: { $0.id == row.id }) else { return }
        let key = generation
        phase = .preparing
        page = nil
        self.catalog = nil
        do {
            // Both exchanges can block. Capture only the admitted grant so
            // a delayed cancellation cannot disconnect a replacement source.
            let stream = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let recording = try await ListenerWorker().run { try catalog.prepare(row) }
                guard generation == key, recording.active else { throw LocalError.file }
                try Task.checkCancellation()
                return try await recording.open()
            } onCancel: { source.cancel() }
            guard generation == key else { return }
            guard stream.recording.active, !Task.isCancelled else { stop(.failed); return }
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
            position = stream.format.sampledTime(value)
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
        page = nil
        phase = reason
        route = nil
        position = 0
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
                if player.phase == .results, let page = player.page {
                    let source = player.generation
                    ListenerSearch(player: player, source: source, page: page).id(page.id)
                    if page.sourceTagsOnly { Text("Edits unavailable. Showing original tags.") }
                    if page.rows.isEmpty { Text("No matching recordings.") }
                    ForEach(page.rows) { row in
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
                    ViewThatFits(in: .horizontal) {
                        if !type.isAccessibilitySize {
                            HStack { transport(row) }.fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading) { transport(row) }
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

    @ViewBuilder private func transport(_ row: ListenerRow) -> some View {
        Button("Back 10 s") { player.seek(player.position - 10, selection: row.id) }
        Button(player.active ? "Pause" : "Play") {
            if player.active { player.pause() } else { player.play() }
        }
        Button("Forward 10 s") { player.seek(player.position + 10, selection: row.id) }
    }
}

private struct ListenerSearch: View {
    let player: ListenerPlayer
    let source: UUID
    let page: ListenerPage
    @Environment(\.dynamicTypeSize) private var type
    @ViewState private var query: String

    init(player: ListenerPlayer, source: UUID, page: ListenerPage) {
        self.player = player
        self.source = source
        self.page = page
        _query = ViewState(initialValue: page.query)
    }

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        layout {
            TextField("Search the server", text: $query).onSubmit { submit(.search(query)) }
            Button("Search") { submit(.search(query)) }.frame(minHeight: 44)
        }
        if !ListenerCatalog.accepts(query) { Text("Use up to 256 characters on one line.") }
        if page.restarted { Text("The library changed. Results restarted at page 1.") }
        if !query.utf8.elementsEqual(page.query.utf8) {
            Text("Showing previous results until you search.")
            Button("Restore search") { query = page.query }.frame(minHeight: 44)
        } else if page.number > 1 || page.hasNext {
            Text("Page \(page.number)").font(.headline).accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack { controls }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { controls }
            }.buttonStyle(.bordered).controlSize(.large)
        }
    }

    @ViewBuilder private var controls: some View {
        if page.number > 2 || (page.number > 1 && !page.hasPrevious) {
            Button("First") { submit(.first(page)) }
        }
        if page.hasPrevious { Button("Previous") { submit(.previous(page)) } }
        if page.hasNext { Button("Next") { submit(.next(page)) } }
    }

    private func submit(_ action: ListenerPageRequest) {
        Task { await player.load(action, source: source, displayed: page.id) }
    }
}
