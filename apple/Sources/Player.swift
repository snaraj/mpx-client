import AVFoundation
import MediaPlayer
import Observation

struct Entry: Identifiable, Equatable {
    let id: UInt64
    let number: UInt64
    let track: Track
}

@MainActor @Observable
final class Player {
    enum Phase: String { case ready = "Ready", preparing = "Preparing", playing = "Playing",
                        paused = "Paused", unavailable = "Unavailable", ended = "Queue finished" }

    private let writer: Library.Writer
    var library: Library { writer.library }
    private let queue: UInt64
    private let output: any PlaybackOutput
    private enum OutputRequest: Equatable { case idle, active(UUID), stopping }
    private var request = OutputRequest.idle
    private var lastDisruption: ContinuousClock.Instant?
    private var pauseReason: String?
    var status: String { pauseReason ?? phase.rawValue }
    #if os(iOS)
    @ObservationIgnored private var bindings: AudioBindings?
    #endif
    private(set) var catalog = TrackCatalog()
    var tracks: [Track] { catalog.tracks }
    private(set) var entries: [Entry] = []
    private(set) var current: Entry?
    private(set) var phase = Phase.ready
    private(set) var position: Double = 0
    private(set) var route: String?
    private(set) var importing = false
    private(set) var saveFailed = false
    var notice: String?
    var active: Bool { phase == .playing || phase == .preparing }
    private var pending: Snapshot?
    private(set) var writing = false

    static func open(_ library: Library, output: any PlaybackOutput = Output()) async throws -> Player {
        let (writer, saved) = try await Task.detached {
            let writer = try Library.Writer(library)
            return (writer, try library.restore())
        }.value
        return try Player(writer: writer, saved: saved, output: output)
    }

    private init(writer: Library.Writer, saved: Snapshot?, output: any PlaybackOutput) throws {
        try saved?.validate()
        self.writer = writer
        self.output = output
        queue = mpx_queue_create()
        guard queue != 0 else { throw LocalError.session }
        guard let saved else { return }
        catalog = TrackCatalog(saved.tracks)
        for (index, number) in saved.order.enumerated() {
            let id = mpx_enqueue(queue, number)
            guard id != 0 else { throw LocalError.session }
            if saved.index == index, !mpx_select(queue, id) { throw LocalError.session }
        }
        refresh()
        if current != nil {
            position = saved.position
            phase = .paused
        }
    }

    deinit { mpx_queue_destroy(queue) }

    func add(_ urls: [URL]) async {
        guard !importing, !urls.isEmpty else { return }
        guard urls.count <= 32, tracks.count + urls.count <= Library.maxTracks else {
            notice = "Choose up to 32 files at a time. This build holds up to 500 recordings."
            return
        }
        importing = true
        defer { importing = false }
        var failed = 0
        for source in urls {
            let available = Library.quota - tracks.reduce(0) { $0 + $1.bytes }
            do {
                let track = try await Task.detached(priority: .utility) { [library] in
                    try library.copy(source, available: available)
                }.value
                catalog.append(track)
                checkpoint()
            } catch { failed += 1 }
        }
        if failed > 0 {
            notice = "\(failed) could not be saved. Check space, file access and PCM WAV format. Limit 512 MiB each, 2 GiB total."
        }
    }

    // Queue numbers and occurrence IDs stay fixed. Refresh the displayed
    // metadata without stopping output or selecting another occurrence.
    func rename(_ track: Track, to draft: String) -> Bool {
        guard catalog.rename(track, to: draft) else { return false }
        refresh()
        checkpoint()
        return true
    }

    func enqueue(_ track: Track, play: Bool = false) {
        guard let index = tracks.firstIndex(of: track) else { return }
        let id = mpx_enqueue(queue, UInt64(index + 1))
        guard id > 0 else { notice = "Queue full. Remove an item first."; return }
        refresh()
        if play { select(id) } else { checkpoint() }
    }

    // Stop the previous graph before changing occurrence or cursor. A route
    // notification can arrive inline during stop. Its pause then wins and
    // this older transition must leave the checkpoint alone.
    private func retireForTransition() -> Bool {
        guard active else { return true }
        sample()
        guard active else { return false }
        request = .stopping
        output.stop(discardGraph: false)
        guard request == .stopping else { return false }
        request = .idle
        return true
    }

    func select(_ id: UInt64) {
        guard entries.contains(where: { $0.id == id }), retireForTransition(),
              mpx_select(queue, id) else { return }
        refresh()
        position = 0
        start()
    }

    func move(_ id: UInt64, to index: Int) {
        guard entries.indices.contains(index), mpx_move(queue, id, UInt64(index)) else { return }
        refresh()
        checkpoint()
    }

    func remove(_ id: UInt64) {
        guard mpx_remove(queue, id) else { return }
        refresh()
        checkpoint()
    }

    private func refresh() {
        entries = (0..<mpx_count(queue)).map { index in
            let id = mpx_occurrence(queue, index)
            let number = mpx_track(queue, id)
            return Entry(id: id, number: number, track: tracks[Int(number) - 1])
        }
        let id = mpx_current(queue)
        current = entries.first { $0.id == id }
    }

    func toggle() {
        if active { pause() }
        else if current != nil { start() }
        else if let first = entries.first { select(first.id) }
    }

    private func start() {
        guard let track = current?.track else { return }
        let token = UUID()
        request = .active(token)
        pauseReason = nil
        phase = .preparing
        route = nil
        if position >= track.format.seconds { position = 0 }
        checkpoint()
        output.play(path: library.file(track.id), format: track.format, seconds: position) { [weak self] event in
            guard let self, self.request == .active(token) else { return }
            switch event {
            case .started(let route):
                self.phase = .playing
                self.route = route
                self.publish()
            case .ended:
                self.next()
            case .failed:
                self.request = .idle
                self.phase = .unavailable
                self.route = nil
                self.notice = "Cannot play this copy. Check the file and audio output."
                self.releaseSession()
                self.checkpoint()
            }
        }
    }

    func next() {
        guard current != nil, retireForTransition() else { return }
        let resume = active
        pauseReason = nil
        route = nil
        position = 0
        let advanced = mpx_advance(queue)
        refresh()
        phase = advanced ? .paused : .ended
        if advanced && resume { start() }
        else {
            releaseSession()
            checkpoint()
        }
    }

    enum AudioChange: Sendable {
        case interruptionBegan, interruptionEnded, unplugged, noOutput, servicesLost, servicesReset
    }

    enum MediaCommand: Sendable { case play, pause, toggle, next, seek(Double) }

    func apply(_ command: MediaCommand, receivedAt: ContinuousClock.Instant) {
        // A lock-screen command already in flight when output was lost
        // cannot resume or advance a freshly paused occurrence.
        if let lastDisruption, receivedAt <= lastDisruption { return }
        switch command {
        case .play: if !active { toggle() }
        case .pause: pause()
        case .toggle: toggle()
        case .next: next()
        case .seek(let position): seek(position)
        }
    }

    func receive(_ change: AudioChange) {
        if change != .interruptionEnded { lastDisruption = .now }
        switch change {
        case .interruptionBegan: suspend("Paused · Interrupted")
        case .interruptionEnded: break
        case .unplugged: suspend("Paused · Output disconnected")
        case .noOutput: suspend("Paused · No output available")
        case .servicesLost, .servicesReset: suspend("Paused · Audio services changed", discardGraph: true)
        }
    }

    func pause() { suspend(nil) }

    private func suspend(_ reason: String?, discardGraph: Bool = false) {
        guard active else { return }
        let retiring = request == .stopping
        request = .idle
        if !retiring && !discardGraph { sample() }
        phase = .paused
        pauseReason = reason
        route = nil
        if !retiring { output.stop(discardGraph: discardGraph) }
        if !discardGraph { releaseSession() }
        checkpoint()
    }

    private func releaseSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func seek(_ seconds: Double) {
        guard let track = current?.track, seconds.isFinite else { return }
        let target = min(max(0, seconds), track.format.seconds)
        if active && target == track.format.seconds { next(); return }
        guard retireForTransition() else { return }
        position = target
        if active { start() } else { checkpoint() }
    }

    func sample() {
        if phase == .playing, let cursor = output.position { position = cursor }
    }

    var snapshot: Snapshot {
        Snapshot(version: 1, tracks: tracks, order: entries.map(\.number),
                 index: entries.firstIndex { $0.id == current?.id }, position: position)
    }

    // Coalesce rapid edits to at most one write in flight and one successor.
    func checkpoint() {
        publish()
        pending = snapshot
        guard !writing else { return }
        writing = true
        Task {
            while let data = pending {
                pending = nil
                saveFailed = await Task.detached(priority: .utility) { [writer] in
                    do { try writer.save(data); return false } catch { return true }
                }.value
            }
            writing = false
        }
    }

    private func publish() {
        #if os(iOS)
        guard let track = current?.track else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyPlaybackDuration: track.format.seconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: phase == .playing ? 1.0 : 0.0]
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    #if os(iOS)
    func installControls() {
        guard bindings == nil else { return }
        let bindings = AudioBindings(player: self)
        self.bindings = bindings
        let center = MPRemoteCommandCenter.shared()
        bindings.bind(center.playCommand) { _ in .play }
        bindings.bind(center.pauseCommand) { _ in .pause }
        bindings.bind(center.togglePlayPauseCommand) { _ in .toggle }
        bindings.bind(center.nextTrackCommand) { _ in .next }
        bindings.bind(center.changePlaybackPositionCommand) { event in
            guard let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime,
                  seconds.isFinite else { return nil }
            return .seek(seconds)
        }
    }
    #endif
}

#if os(iOS)
final class AudioDisruptions {
    private var observers: [NSObjectProtocol] = []

    init(_ receive: @escaping @MainActor @Sendable (Player.AudioChange) -> Void) {
        func observe(_ name: Notification.Name, _ decode: @escaping @Sendable (Notification) -> Player.AudioChange?) {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let change = decode(note) else { return }
                MainActor.assumeIsolated { receive(change) }
            }
            observers.append(token)
        }
        observe(AVAudioSession.interruptionNotification) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            return raw == AVAudioSession.InterruptionType.ended.rawValue
                ? .interruptionEnded : .interruptionBegan
        }
        observe(AVAudioSession.routeChangeNotification) { note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                return .unplugged
            } else if raw == AVAudioSession.RouteChangeReason.noSuitableRouteForCategory.rawValue
                        || AVAudioSession.sharedInstance().currentRoute.outputs.isEmpty {
                return .noOutput
            }
            return nil
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { _ in .servicesLost }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .servicesReset }
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }
}

// The player owns exactly one set of callbacks, independent of SwiftUI view
// lifetime. Remove only these registrations when its session goes away.
private final class AudioBindings {
    private let disruptions: AudioDisruptions
    private var commands: [(MPRemoteCommand, Any)] = []

    private weak var player: Player?

    init(player: Player) {
        self.player = player
        disruptions = AudioDisruptions { [weak player] in player?.receive($0) }
    }

    func bind(_ command: MPRemoteCommand,
              _ decode: @escaping @Sendable (MPRemoteCommandEvent) -> Player.MediaCommand?) {
        let token = command.addTarget { @Sendable [weak player] event in
            let now = ContinuousClock.now
            guard let player, let action = decode(event) else { return .commandFailed }
            Task { @MainActor in player.apply(action, receivedAt: now) }
            return .success
        }
        commands.append((command, token))
    }

    deinit {
        for (command, token) in commands { command.removeTarget(token) }
    }
}
#endif
