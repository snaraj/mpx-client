import SwiftUI
import Observation
import os
#if os(iOS)
import AVFoundation
#endif

/// Foreground player for one explicit, preauthorized observer. No local
/// checkpoint, control grant, speculative selection or implicit fallback.
@MainActor @Observable
final class ListenerPlayer: PlaybackCaptureTarget {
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
    @ObservationIgnored private var attempt: PlaybackAttempt?
    // The retirement callback can reach the main actor before the cancelled
    // task resumes. Mark the cause before cancelling only this task's source.
    private struct SelectionTrace: Sendable {
        private struct State {
            var cancelled = false
            var interrupted: PlaybackAttempt?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var stage: PlaybackStage
        init(stage: PlaybackStage = .prepare) { self.stage = stage }
        var cancelled: Bool { state.withLock { $0.cancelled } }
        func cancel() { state.withLock { $0.cancelled = true } }
        func retire(_ attempt: PlaybackAttempt) { state.withLock { $0.interrupted = attempt } }
        var interrupted: PlaybackAttempt? { state.withLock { $0.cancelled ? nil : $0.interrupted } }
    }
    @ObservationIgnored private var selectionTrace: SelectionTrace?
    @ObservationIgnored private var pageTrace: SelectionTrace?

    private func recordSelectionCancellation(_ explicit: Bool = false) {
        guard let trace = selectionTrace,
              explicit || trace.cancelled else { return }
        attempt?.record(trace.stage, .cancelled)
        if phase == .browsing {
            pendingTap?.attempt?.record(.pageWait, .cancelled)
            pendingTap = nil
        } else {
            attempt?.record(.end, .cancelled)
        }
        attempt = nil
        selectionTrace = nil
    }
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
                self.recordSelectionCancellation()
                if self.phase == .browsing, let attempt = self.pendingTap?.attempt ?? self.attempt {
                    self.selectionTrace?.retire(attempt)
                }
                (self.pendingTap?.attempt ?? self.attempt)?.record(.session, .unavailable)
                self.stop(.failed)
            }
        }
        await load(.search(""), source: key, displayed: nil)
        if generation == key, phase == .results, source.profile == .listening, source is any TimedListenerChannel {
            PlaybackJournal.shared.offerTiming(for: key)
        }
    }

    private func recordIssue(_ error: Error, on original: PlaybackAttempt? = nil) {
        guard let attempt = original ?? pendingTap?.attempt ?? attempt,
              let fault = error as? ListenerCatalogError else { return }
        switch fault {
        case .retired: attempt.record(.session, .unavailable)
        case .changed: attempt.record(.publication, .unavailable)
        case .stale: attempt.record(.stale, .unavailable)
        default: break
        }
    }

    private func pageFailed(_ error: Error, source key: UUID, trace: SelectionTrace?) {
        if generation == key {
            abandonPage(error)
        } else if !Task.isCancelled, let original = trace?.interrupted,
                  let fault = error as? ListenerCatalogError, fault == .changed || fault == .stale {
            // The catalog retires first, then throws. Preserve that later
            // explanation only for the interrupted operation and window.
            recordIssue(fault, on: original)
        }
    }

    private func abandonPage(_ error: Error? = nil) {
        recordSelectionCancellation(Task.isCancelled || error is CancellationError)
        if let error { recordIssue(error) }
        stop(.failed)
    }

    // Check the current channel's own budget immediately before admission.
    // A live edit after a submitted prefix needs a new unfiltered first page.
    // Its draft and pattern are never sent to the server.
    var canContinueSearch: Bool {
        guard let channel, let tail = pages.last, stream == nil else { return false }
        let remaining = (channel as? any ListenerSearchAllowance)?.remainingSearchRequests
        return ListenerSearchWindow.permits(pages, remaining: remaining, restart: !tail.query.isEmpty)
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
        if case .next(let origin) = action {
            if pages.count >= ListenerSearchWindow.history {
                guard origin.query.isEmpty, pages.last?.id == origin.id, canContinueSearch else { return }
            }
            appending = true
        } else { pages.removeAll() }
        attempt = PlaybackJournal.shared.begin(.catalog)
        // A tap can join an append that started before capture. Every load
        // has a fresh attempt during capture. Cancellation or retirement
        // ends this connection, so its loads can reuse one marker.
        if appending || attempt != nil {
            if pageTrace == nil { pageTrace = SelectionTrace(stage: .catalog) }
            selectionTrace = pageTrace
        }
        let cancellation = selectionTrace
        phase = .browsing
        page = nil
        do {
            let (current, result) = try await withTaskCancellationHandler {
                try await ListenerWorker().run { [catalog] in
                    let current = try catalog ?? ListenerCatalog(channel: source)
                    return (current, try current.load(action))
                }
            } onCancel: {
                cancellation?.cancel()
                source.cancel()
            }
            guard generation == key else { return }
            guard source.active, !Task.isCancelled else { abandonPage(); return }
            selectionTrace = nil
            attempt?.record(.catalog)
            attempt = nil
            catalog = current
            if !appending || result.number == 1 { pages.removeAll() }
            pages.append(result)
            page = result
            phase = .results
            appending = false
            if let tap = pendingTap {
                pendingTap = nil
                await chooseVisible(tap.id, source: key, replay: tap, accepted: {})
            }
        } catch {
            pageFailed(error, source: key, trace: cancellation)
        }
    }

    // Keep only the current search, bounded by its byte and request budgets.
    // A tap during a page fetch is coalesced to the most recent visible row.
    private(set) var pages = [ListenerPage]() {
        didSet {
            previews.update(source: generation, pages: pages)
            displayVisit?.checkPublication()
            for visit in Array(projectedVisits.values) { visit.checkPublication() }
        }
    }
    let previews = ShelfAttachment()
    var projectedVisits: [UUID: LibraryDisplayVisit] = [:]
    @ObservationIgnored var displayVisit: LibraryDisplayVisit?
    func matchesDisplay(_ interest: LibraryDisplayVisit.Selection,
                        binding: LibraryDisplayVisit.Binding) -> Bool {
        guard displaySource == interest.source, let channel,
              channel.library.utf8.elementsEqual(binding.library.utf8),
              let page = pages.first(where: { $0.id == interest.page }),
              page.matchesDisplayGeneration(binding.generation) else { return false }
        return true
    }

    var displaySource: UUID? { channel?.active == true ? generation : nil }

    // The host chooses an exact subset of a currently loaded page. The
    // request is a local freshness check, never an authorization.
    func prepareDisplay(page id: UUID, rows: [UUID]) -> ShelfAttachment.Request? {
        guard let source = displaySource, let page = pages.first(where: { $0.id == id }) else {
            previews.clear()
            return nil
        }
        return previews.prepare(source: source, page: page, rows: rows)
    }

    private struct PendingTap {
        let id: UUID
        let attempt: PlaybackAttempt?
    }
    private var pendingTap: PendingTap?
    private var appending = false

    // Update display state only for an accepted tap. While revisiting an
    // earlier page another tap cannot replace the in-flight selection.
    func chooseVisible(_ id: UUID, source key: UUID, accepted: () -> Void = {}) async {
        await chooseVisible(id, source: key, replay: nil, accepted: accepted)
    }

    private func chooseVisible(_ id: UUID, source key: UUID, replay: PendingTap?, accepted: () -> Void) async {
        guard generation == key, !Task.isCancelled, let source = channel, let catalog,
              let index = pages.firstIndex(where: { $0.rows.contains { $0.id == id && $0.playable } }),
              let offset = pages[index].rows.firstIndex(where: { $0.id == id }) else {
            replay?.attempt?.record(.pageWait, .cancelled)
            return
        }
        let journal = PlaybackJournal.shared
        if appending && phase == .browsing {
            pendingTap?.attempt?.record(.pageWait, .cancelled)
            let tap = journal.begin(.selection, .ok)
            tap?.record(.pageWait, .pending)
            pendingTap = PendingTap(id: id, attempt: tap)
            accepted()
            return
        }
        guard phase == .results, let current = page else { return }
        var trace: PlaybackAttempt?
        if let replay {
            trace = replay.attempt
            trace?.record(.pageWait)
        } else {
            trace = journal.begin(.selection, .ok)
            accepted()
        }
        let target = pages[index]
        if target.id != current.id {
            let prefix = pages.prefix(pages.count > ListenerSearchWindow.history ? index : 0)
            attempt = journal.step(.revisit, after: trace)
            selectionTrace = attempt.map { _ in SelectionTrace(stage: .revisit) }
            let cancellation = selectionTrace
            phase = .browsing
            page = nil
            do {
                let verified = try await withTaskCancellationHandler {
                    try await ListenerWorker().run {
                        try catalog.revisit(target, from: current, afterReplaying: prefix)
                    }
                } onCancel: {
                    cancellation?.cancel()
                    source.cancel()
                }
                guard generation == key else { return }
                guard source.active, !Task.isCancelled else { abandonPage(); return }
                // Keep the rest of the search visible. Only the refreshed
                // page can authorize a selection on this channel.
                selectionTrace = nil
                attempt?.record(.revisit)
                trace = attempt
                attempt = nil
                pages[index] = verified
                page = verified
                phase = .results
            } catch {
                pageFailed(error, source: key, trace: cancellation)
                return
            }
        }
        await select(rows[offset], after: trace)
    }

    func select(_ row: ListenerRow) async {
        await select(row, after: nil)
    }

    private func select(_ row: ListenerRow, after tap: PlaybackAttempt?) async {
        guard !Task.isCancelled, phase == .results, let catalog, let source = channel, row.playable,
              rows.contains(where: { $0.id == row.id }) else {
            tap?.record(.selection, .cancelled)
            return
        }
        let key = generation
        attempt = PlaybackJournal.shared.step(.play, after: tap)
        selectionTrace = attempt.map { _ in SelectionTrace() }
        let cancellation = selectionTrace
        attempt?.record(.prepare, .pending)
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
                attempt?.record(.prepare)
                selectionTrace?.stage = .probe
                attempt?.record(.probe, .pending)
                let journal = PlaybackJournal.shared
                let measure = attempt == nil || source.profile != .listening ? nil : source as? any TimedListenerChannel
                let permission = measure == nil ? nil : attempt.flatMap { journal.timing(for: $0, source: key) }
                measure?.measureFirstRange(permission)
                var accepted = false
                defer {
                    let sample = measure?.finishMeasurement(accepted: accepted)
                    let paired = permission != nil && journal.permission === permission
                    journal.withdrawTiming(for: key)
                    if let sample, generation == key, let attempt {
                        journal.add(attempt, .firstByte, .ok, duration: sample.milliseconds,
                                    split: paired ? sample.split : nil)
                    }
                }
                let opened = try await recording.open()
                accepted = true
                return opened
            } onCancel: {
                cancellation?.cancel()
                source.cancel()
            }
            guard generation == key else { return }
            guard stream.recording.active, !Task.isCancelled else {
                recordSelectionCancellation(Task.isCancelled)
                stop(.failed)
                return
            }
            selectionTrace = nil
            attempt?.record(.probe)
            self.stream = stream
            play()
        } catch {
            if generation == key {
                recordSelectionCancellation(Task.isCancelled || error is CancellationError)
                recordIssue(error)
                if let trace = selectionTrace { attempt?.record(trace.stage, .failed) }
                stop(.failed)
            }
        }
    }

    func sample() {
        guard let stream else { return }
        guard stream.recording.active else { stop(.failed); return }
        if phase == .playing, let value = output.position, value.isFinite {
            position = stream.format.sampledTime(value)
        }
    }

    func attachCapture(for token: UUID, make: () -> PlaybackAttempt?) {
        guard playback == token, active else { return }
        attempt = make()
        (output as? Output)?.attempt = attempt
    }

    func play() {
        guard let stream, phase == .preparing || phase == .paused || phase == .ended else { return }
        let journal = PlaybackJournal.shared
        attempt = phase == .preparing ? journal.continuing(attempt) : journal.begin(.resume)
        guard stream.recording.active else { attempt?.record(.session, .unavailable); stop(.failed); return }
        if position >= stream.format.seconds { position = 0 }
        let key = UUID()
        playback = key
        journal.follow(self, playback: key)
        phase = .buffering
        (output as? Output)?.attempt = attempt
        output.play(stream: stream, seconds: position) { [weak self] event in
            guard let self, self.playback == key else { return }
            guard stream.recording.active else { self.stop(.failed); return }
            switch event {
            case .started(let route):
                if !(self.output is Output) { self.attempt?.record(.start) }
                self.route = route
                self.phase = .playing
            case .ended:
                self.attempt?.record(.end)
                self.attempt = nil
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
        attempt?.record(.pause, .cancelled)
        attempt = nil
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
        if change == .unplugged || change == .noOutput { attempt?.record(.route, .unavailable) }
        attempt?.record(.interrupted, .cancelled)
        stop(.stopped, discardGraph: change == .servicesLost || change == .servicesReset)
    }

    private func stop(_ reason: Phase, discardGraph: Bool = false) {
        recordSelectionCancellation(reason == .stopped)
        let stage: PlaybackStage = phase == .browsing ? selectionTrace?.stage ?? .catalog : .end
        selectionTrace = nil
        pageTrace = nil
        pendingTap?.attempt?.record(.pageWait, reason == .failed ? .failed : .cancelled)
        attempt?.record(stage, reason == .failed ? .failed : .cancelled)
        attempt = nil
        let old = channel
        let playing = active
        PlaybackJournal.shared.withdrawTiming(for: generation)
        generation = UUID()
        playback = UUID()
        #if os(iOS)
        disruptions = nil
        #endif
        pages.removeAll()
        appending = false
        pendingTap = nil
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
