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
    private let output = Output()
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

    static func open(_ library: Library) async throws -> Player {
        let (writer, saved) = try await Task.detached {
            let writer = try Library.Writer(library)
            return (writer, try library.restore())
        }.value
        return try Player(writer: writer, saved: saved)
    }

    private init(writer: Library.Writer, saved: Snapshot?) throws {
        try saved?.validate()
        self.writer = writer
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

    func enqueue(_ track: Track, play: Bool = false) {
        guard let index = tracks.firstIndex(of: track) else { return }
        let id = mpx_enqueue(queue, UInt64(index + 1))
        guard id > 0 else { notice = "Queue full. Remove an item first."; return }
        refresh()
        if play { select(id) } else { checkpoint() }
    }

    func select(_ id: UInt64) {
        guard mpx_select(queue, id) else { return }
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
        phase = .preparing
        route = nil
        if position >= track.format.seconds { position = 0 }
        checkpoint()
        output.play(path: library.file(track.id), format: track.format, seconds: position) { [weak self] event in
            guard let self else { return }
            switch event {
            case .started(let route):
                self.phase = .playing
                self.route = route
                self.publish()
            case .ended:
                self.next()
            case .failed:
                self.phase = .unavailable
                self.notice = "Cannot play this copy. Check the file and audio output."
                self.releaseSession()
                self.publish()
            }
        }
    }

    func next() {
        guard current != nil else { return }
        let resume = active
        output.stop()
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

    func pause() {
        guard active else { return }
        sample()
        output.stop()
        phase = .paused
        route = nil
        releaseSession()
        checkpoint()
    }

    private func releaseSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func seek(_ seconds: Double) {
        guard let track = current?.track, seconds.isFinite else { return }
        position = min(max(0, seconds), track.format.seconds)
        if active {
            if position == track.format.seconds { next() } else { start() }
        } else { checkpoint() }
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
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in if let self, !self.active { self.toggle() } }
            return .success
        }
        center.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        center.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(seconds) }
            return .success
        }
    }
    #endif
}
