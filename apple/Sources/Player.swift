import AVFoundation
import MediaPlayer
import Observation

struct Entry: Identifiable, Equatable {
    let id: UInt64
    let number: UInt64
    let track: Track
}

// Accessibility labels use the position in the full local library, never
// the filtered result or queue. Track identity and displayed titles stay intact.
private struct LibraryLabels {
    private var first: [String: (UUID, Int)] = [:]
    private var duplicate: [UUID: Int] = [:]

    init(_ tracks: [Track] = []) {
        for (index, track) in tracks.enumerated() { add(track, number: index + 1) }
    }

    mutating func add(_ track: Track, number: Int) {
        if let (id, original) = first[track.title] {
            duplicate[id] = original
            duplicate[track.id] = number
        } else {
            first[track.title] = (track.id, number)
        }
    }

    func name(_ track: Track) -> String {
        guard let number = duplicate[track.id] else { return track.title }
        // Reserve all literal titles. Generated labels for different copies
        // cannot match each other because each ends with its own library
        // number and, only on a collision, an explicit label number.
        let base = "\(track.title), library item \(number)"
        var candidate = base
        var suffix = 2
        while first[candidate] != nil {
            candidate = "\(base), label \(suffix)"
            suffix += 1
        }
        return candidate
    }
}

private final class LocalQueue {
    let value: UInt64
    init(_ value: UInt64) { self.value = value }
    deinit { mpx_queue_destroy(value) }
}

@MainActor @Observable
final class Player: PlaybackCaptureTarget {
    enum Phase: String { case ready = "Ready", preparing = "Preparing", playing = "Playing",
                        paused = "Paused", unavailable = "Unavailable", ended = "Queue finished" }

    private let writer: Library.Writer
    var library: Library { writer.library }
    @ObservationIgnored private var handle: LocalQueue
    private var queue: UInt64 { handle.value }
    // Rust occurrence numbers are local to each queue handle. Never let
    // an old row action or slider address a new queue by accident.
    @ObservationIgnored private var occurrenceBase: UInt64 = 0
    @ObservationIgnored private var lastOccurrence: UInt64 = 0
    private let output: any PlaybackOutput
    private enum OutputRequest: Equatable { case idle, active(UUID), stopping }
    private var request = OutputRequest.idle
    @ObservationIgnored private var attempt: PlaybackAttempt?
    private var lastDisruption: ContinuousClock.Instant?
    private var pauseReason: String?
    var status: String { pauseReason ?? phase.rawValue }
    #if os(iOS)
    @ObservationIgnored private var bindings: AudioBindings?
    #endif
    private(set) var catalog = TrackCatalog()
    var tracks: [Track] { catalog.tracks }
    private var labels = LibraryLabels()
    func libraryName(_ track: Track) -> String { labels.name(track) }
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
            var saved: Snapshot?
            let writer = try Library.Writer(library, restoring: &saved)
            if let marked = saved, marked.removal != nil {
                if let clean = try? writer.finishRemoval(marked) { saved = clean }
            }
            return (writer, saved)
        }.value
        return try Player(writer: writer, saved: saved, output: output)
    }

    private init(writer: Library.Writer, saved: Snapshot?, output: any PlaybackOutput) throws {
        try saved?.validate()
        self.writer = writer
        self.output = output
        handle = LocalQueue(mpx_queue_create())
        guard queue != 0 else { throw LocalError.session }
        guard let saved else { return }
        if saved.removal != nil { removal = .retry(saved) }
        catalog = TrackCatalog(saved.tracks)
        labels = LibraryLabels(saved.tracks)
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

    // A copy removal reserves the player across both asynchronous writes.
    // The old queue stays live until the new session has committed. Keep
    // the durable cleanup record through any later failure.
    private enum Removal {
        case idle, committing, retry(Snapshot), uncertain
    }
    private var removal = Removal.idle
    var removalBlocked: Bool {
        if case .idle = removal { return false }
        return true
    }
    var reopenRequired: Bool {
        if case .uncertain = removal { return true }
        return false
    }
    var cleanupRequired: Bool {
        if case .retry = removal { return true }
        return false
    }

    private(set) var visitingListener = false

    func enterListener() -> Bool {
        guard canChangeQueue else { return false }
        visitingListener = true
        queueRequest = UUID()
        #if os(iOS)
        if bindings != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
        #endif
        return true
    }

    func leaveListener() {
        guard visitingListener else { return }
        lastDisruption = .now
        visitingListener = false
        publish()
    }

    var canRemoveCopy: Bool {
        canChangeQueue
    }

    enum QueueAction { case save, restore }
    private(set) var queueAction: QueueAction?
    private(set) var queueRequest = UUID()
    var editingBlocked: Bool { visitingListener || removalBlocked || queueAction != nil }
    var canChangeQueue: Bool {
        !editingBlocked && !active && !importing && !writing && pending == nil && !saveFailed
    }

    func saveQueue(_ token: UUID) async -> Bool { await changeQueue(.save, token) }
    func restoreQueue(_ token: UUID) async -> Bool { await changeQueue(.restore, token) }

    // Only an authorized download host can supply an independent selection.
    // Never use the cached envelope to construct one.
    func saveSourcePlaylist(_ token: UUID, _ source: SourcePlaylist, record: Data,
                            replacing previous: SourcePlaylist?) async -> Bool {
        await changeQueue(.storeSource(source, record, previous), token)
    }

    func restoreSourcePlaylist(_ token: UUID, _ source: SourcePlaylist) async -> Bool {
        await changeQueue(.openSource(source), token)
    }

    private enum QueueChange {
        case save, restore
        case storeSource(SourcePlaylist, Data, SourcePlaylist?)
        case openSource(SourcePlaylist)

        var action: QueueAction {
            switch self {
            case .save, .storeSource: .save
            case .restore, .openSource: .restore
            }
        }
    }

    private func changeQueue(_ change: QueueChange, _ token: UUID) async -> Bool {
        let action = change.action
        guard canChangeQueue else { return false }
        guard token == queueRequest else {
            notice = "The queue changed. Check the current order and try again."
            return false
        }
        queueRequest = UUID()
        queueAction = action
        defer {
            lastDisruption = .now
            queueAction = nil
        }
        let before = snapshot
        do {
            switch change {
            case .save:
                guard !entries.isEmpty else { return false }
                if let current, position >= current.track.format.seconds {
                    notice = "Move the cursor before the end of the recording, then save again."
                    return false
                }
                try await Task.detached(priority: .utility) { [writer, queue] in
                    try writer.saveQueue(before, queue: queue)
                }.value
                notice = "Queue saved on this device."
            case let .storeSource(source, record, previous):
                try await Task.detached(priority: .utility) { [writer] in
                    try writer.saveSourcePlaylist(before, source, record: record, replacing: previous)
                }.value
                notice = "Playlist saved on this device."
            case .restore, .openSource:
                let source: SourcePlaylist?
                if case let .openSource(binding) = change { source = binding } else { source = nil }
                let (raw, seconds) = try await Task.detached(priority: .utility) { [writer] in
                    if let source { return try writer.restoreSourcePlaylist(before, source) }
                    return try writer.restoreQueue(before)
                }.value
                request = .idle
                occurrenceBase = lastOccurrence
                handle = LocalQueue(raw)
                refresh()
                position = seconds
                phase = current == nil ? .ready : .paused
                route = nil
                pauseReason = nil
                publish()
                notice = source == nil ? "Saved queue restored." : "Offline playlist restored."
            }
            return true
        } catch LocalError.uncertainCommit {
            removal = .uncertain
        } catch LocalError.noSavedQueue {
            notice = entries.isEmpty ? "No saved queue. Add songs, then choose Save Queue." :
                "No saved queue. Choose Save Queue to keep this one."
        } catch LocalError.missingSavedCopy {
            notice = entries.isEmpty ? "A saved copy is missing. Add songs, then choose Save Queue to replace the saved list." :
                "A saved copy is missing. Choose Save Queue to replace the saved list."
        } catch {
            notice = action == .save ? "Could not save the queue. Check storage and the saved audio." :
                "Could not restore the queue. Check for a missing queue or a changed or deleted copy."
        }
        return false
    }

    func removeCopy(_ track: Track) async -> Bool {
        guard canRemoveCopy, let index = tracks.firstIndex(of: track) else { return false }
        let raw = mpx_queue_without_copy(queue, UInt64(index + 1), UInt64(tracks.count))
        guard raw != 0 else { return false }
        let reduced = LocalQueue(raw)
        let before = snapshot
        var remaining = tracks
        remaining.remove(at: index)
        let order = (0..<mpx_count(raw)).map { mpx_track_at(raw, $0) }
        let selected = mpx_current(raw)
        let newIndex = (0..<mpx_count(raw)).first { mpx_occurrence(raw, $0) == selected }
        let after = Snapshot(version: 1, tracks: remaining, order: order,
                             index: newIndex.map { Int($0) }, position: selected == 0 ? 0 : position)
        removal = .committing
        queueRequest = UUID()
        defer { lastDisruption = .now }
        let marked: Snapshot
        do {
            marked = try await Task.detached(priority: .utility) { [writer] in
                try writer.stageRemoval(before: before, after: after, track: track)
            }.value
        } catch LocalError.uncertainCommit {
            removal = .uncertain
            return false
        } catch {
            removal = .idle
            return false
        }
        catalog.remove(at: index)
        labels = LibraryLabels(tracks)
        handle = reduced
        refresh()
        if current == nil {
            position = 0
            phase = .ready
            pauseReason = nil
            route = nil
        }
        publish()
        await cleanUp(marked)
        return true
    }

    func retryRemoval() async {
        guard case .retry(let marked) = removal else { return }
        removal = .committing
        await cleanUp(marked)
        lastDisruption = .now
    }

    private func cleanUp(_ marked: Snapshot) async {
        do {
            _ = try await Task.detached(priority: .utility) { [writer] in
                try writer.finishRemoval(marked)
            }.value
            removal = .idle
        } catch {
            removal = .retry(marked)
        }
    }

    func add(_ urls: [URL]) async {
        guard !editingBlocked, !importing, !urls.isEmpty else { return }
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
                labels.add(track, number: tracks.count)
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
        guard !editingBlocked, catalog.rename(track, to: draft) else { return false }
        labels = LibraryLabels(tracks)
        refresh()
        checkpoint()
        return true
    }

    func enqueue(_ track: Track, play: Bool = false) {
        guard !editingBlocked, let index = tracks.firstIndex(of: track) else { return }
        let id = mpx_enqueue(queue, UInt64(index + 1))
        guard id > 0 else { notice = "Queue full. Remove an item first."; return }
        refresh()
        if play { select(id + occurrenceBase) } else { checkpoint() }
    }

    // Stop the previous graph before changing occurrence or cursor. A route
    // notification can arrive inline during stop. Its pause then wins and
    // this older transition must leave the checkpoint alone.
    private func retireForTransition() -> Bool {
        guard active else { return true }
        sample()
        guard active else { return false }
        attempt?.record(.end, .cancelled)
        attempt = nil
        request = .stopping
        output.stop(discardGraph: false)
        guard request == .stopping else { return false }
        request = .idle
        return true
    }

    func select(_ id: UInt64) {
        guard !editingBlocked, entries.contains(where: { $0.id == id }), retireForTransition(),
              mpx_select(queue, id - occurrenceBase) else { return }
        refresh()
        position = 0
        start()
    }

    func move(_ id: UInt64, to index: Int) {
        guard !editingBlocked, id > occurrenceBase, entries.indices.contains(index),
              mpx_move(queue, id - occurrenceBase, UInt64(index)) else { return }
        refresh()
        checkpoint()
    }

    func remove(_ id: UInt64) {
        guard !editingBlocked, id > occurrenceBase, mpx_remove(queue, id - occurrenceBase) else { return }
        refresh()
        checkpoint()
    }

    private func refresh() {
        entries = (0..<mpx_count(queue)).map { index in
            let id = mpx_occurrence(queue, index) + occurrenceBase
            lastOccurrence = max(lastOccurrence, id)
            let number = mpx_track_at(queue, index)
            return Entry(id: id, number: number, track: tracks[Int(number) - 1])
        }
        let id = mpx_current(queue) + occurrenceBase
        current = entries.first { $0.id == id }
    }

    func toggle() {
        guard !editingBlocked else { return }
        if active { pause() }
        else if current != nil { start(phase == .paused ? .resume : .play) }
        else if let first = entries.first { select(first.id) }
    }

    func attachCapture(for token: UUID, make: () -> PlaybackAttempt?) {
        guard request == .active(token) else { return }
        attempt = make()
        (output as? Output)?.attempt = attempt
    }

    private func start(_ action: PlaybackStage = .play) {
        guard let track = current?.track else { return }
        attempt = PlaybackJournal.shared.begin(action)
        (output as? Output)?.attempt = attempt
        let token = UUID()
        request = .active(token)
        PlaybackJournal.shared.follow(self, playback: token)
        pauseReason = nil
        phase = .preparing
        route = nil
        if position >= track.format.seconds { position = 0 }
        checkpoint()
        output.play(path: library.file(track.id), format: track.format, seconds: position) { [weak self] event in
            guard let self, self.request == .active(token) else { return }
            switch event {
            case .started(let route):
                if !(self.output is Output) { self.attempt?.record(.start) }
                self.phase = .playing
                self.route = route
                self.publish()
            case .ended:
                self.attempt?.record(.end)
                self.attempt = nil
                self.next()
            case .failed:
                self.attempt?.record(.end, .failed)
                self.attempt = nil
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
        guard !editingBlocked, current != nil, retireForTransition() else { return }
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
        guard !editingBlocked else { return }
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
        if change == .unplugged || change == .noOutput { attempt?.record(.route, .unavailable) }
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
        attempt?.record(reason == nil ? .pause : .interrupted, .cancelled)
        attempt = nil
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
        guard !editingBlocked, let track = current?.track, seconds.isFinite else { return }
        let target = min(max(0, seconds), track.format.seconds)
        if active && target == track.format.seconds { next(); return }
        guard retireForTransition() else { return }
        position = target
        if active { start(.seek) } else { checkpoint() }
    }

    func sample() {
        guard phase == .playing, let cursor = output.position, let format = current?.track.format,
              cursor.isFinite, cursor >= 0, cursor <= format.seconds else { return }
        position = format.sampledTime(cursor)
    }

    var snapshot: Snapshot {
        Snapshot(version: 1, tracks: tracks, order: entries.map(\.number),
                 index: entries.firstIndex { $0.id == current?.id }, position: position)
    }

    // Coalesce rapid edits to at most one write in flight and one successor.
    func checkpoint() {
        guard !editingBlocked else { return }
        queueRequest = UUID()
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
        // Only a player which installed system playback controls can
        // publish or clear their metadata.
        guard bindings != nil else { return }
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
