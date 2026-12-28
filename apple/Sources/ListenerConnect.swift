import Observation
import SwiftUI
#if os(iOS)
import AVFoundation
#endif

/// One local file owns playback until its sheet closes. Reuse the shelf's
/// playback exclusion without creating a listener visit or changing the queue.
@MainActor @Observable
final class PreviewPlayer: Identifiable {
    enum Phase: String {
        case idle = "Ready", opening = "Opening FLAC", paused = "Paused"
        case buffering = "Buffering", playing = "Playing", ended = "Finished"
        case failed = "Preview unavailable", closed = "Preview closed"
    }

    private let local: Player
    private let output: any PreviewOutput
    private var file: LocalFLAC?
    @ObservationIgnored private var probe: Task<LocalFLAC, Error>?
    @ObservationIgnored private var playback: UUID?
    #if os(iOS)
    @ObservationIgnored private var disruptions: AudioDisruptions?
    #endif
    private(set) var title = ""
    private(set) var position: Double = 0
    private(set) var phase = Phase.idle
    private(set) var failure: String?
    var format: Format? { file?.format }
    var active: Bool { phase == .buffering || phase == .playing }

    init?(_ local: Player, output: any PreviewOutput = Output()) {
        guard local.enterListener() else { return nil }
        self.local = local
        self.output = output
        #if os(iOS)
        // A digital-only output never owns the system audio session.
        if output is Output {
            disruptions = AudioDisruptions { [weak self] in self?.receive($0) }
        }
        #endif
    }

    func open(_ url: URL) async {
        guard phase == .idle else { return }
        phase = .opening
        let task = Task {
            try Task.checkCancellation()
            return try await LocalFLAC.open(url)
        }
        probe = task
        defer { probe = nil }
        do {
            let selected = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard phase == .opening, !Task.isCancelled else {
                selected.cancelPending()
                throw CancellationError()
            }
            file = selected
            title = Track.localTitle(url.lastPathComponent) ?? "FLAC recording"
            phase = .paused
        } catch {
            if phase == .opening {
                fail("Choose a local stereo FLAC file up to 32 MiB with 16-bit or 24-bit audio.")
            }
        }
    }

    func play() {
        guard let file, phase == .paused || phase == .ended else { return }
        if position >= file.format.seconds { position = 0 }
        let token = UUID()
        playback = token
        phase = .buffering
        output.play(preview: file, seconds: position) { [weak self] event in
            guard let self, self.playback == token else { return }
            switch event {
            case .started:
                self.phase = .playing
            case .ended:
                self.playback = nil
                self.phase = .ended
                self.position = self.format?.seconds ?? 0
                self.releaseSession()
            case .failed:
                self.fail("Playback stopped. Check the file and audio output, then choose the file again.")
            }
        }
    }

    func sample() {
        guard phase == .playing, let cursor = output.position, cursor.isFinite, let format else { return }
        position = format.sampledTime(cursor)
    }

    func pause() {
        guard active else { return }
        sample()
        guard active else { return }
        playback = nil
        phase = .paused
        output.stop(discardGraph: false)
        releaseSession()
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite, let format else { return }
        let resume = active
        pause()
        // A synchronous disruption during stop takes precedence over this seek.
        guard phase == .paused || phase == .ended else { return }
        position = min(format.lastFrameSeconds, max(0, seconds))
        phase = .paused
        if resume { play() }
    }

    func receive(_ change: Player.AudioChange) {
        guard change != .interruptionEnded else { return }
        fail("Audio was interrupted. Choose the file again to restart the preview.",
             discardGraph: change == .servicesLost || change == .servicesReset)
    }

    private func fail(_ message: String, discardGraph: Bool = false) {
        guard phase != .closed, phase != .failed else { return }
        failure = message
        retire(.failed, discardGraph: discardGraph)
    }

    func end() {
        guard phase != .closed else { return }
        retire(.closed)
        local.leaveListener()
    }

    private func retire(_ terminal: Phase, discardGraph: Bool = false) {
        let running = active
        phase = terminal
        playback = nil
        #if os(iOS)
        disruptions = nil
        #endif
        probe?.cancel()
        file?.cancelPending()
        file = nil
        title = ""
        if running {
            output.stop(discardGraph: discardGraph)
            if !discardGraph { releaseSession() }
        }
    }

    private func releaseSession() {
        #if os(iOS)
        guard output is Output else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// Keep the local shelf mounted while the listener owns playback. Leaving
/// the sheet restores its current search, queue and paused position.
struct ListenerHome: View {
    let player: Player
    @Environment(\.scenePhase) private var scene
    @ViewState private var visit: ListenerVisit?

    var body: some View {
        Shelf(player: player) {
            guard scene == .active, visit == nil, player.canChangeQueue, player.enterListener() else { return }
            visit = ListenerVisit(player)
        }
        .disabled(visit != nil)
        .sheet(item: $visit) { current in
            ListenerConnect(visit: current) { close(current) }
                .onDisappear { close(current) }
        }
        .onChange(of: scene) {
            if scene != .active, let visit { close(visit) }
        }
    }

    private func close(_ current: ListenerVisit) {
        current.end()
        if visit === current { visit = nil }
    }
}

/// A visit has one source choice, one approval and at most one connection.
/// Rendering a screen can read a local preference but never requests access.
@MainActor @Observable
final class ListenerVisit: Identifiable {
    let local: Player
    let access: ListenerAccess
    let bookmark: ListenerBookmark
    let remote = ListenerPlayer()
    private(set) var selected: String?
    private(set) var browsing = false
    private(set) var busy = false
    private(set) var refused = false
    private var ended = false
    @ObservationIgnored private var work: Task<Void, Never>?

    init(_ local: Player) {
        self.local = local
        let access = ListenerAccess()
        self.access = access
        bookmark = ListenerBookmark(configured: access.bookmark)
    }

    func choose(_ host: String) {
        guard !ended, selected == nil, access.host == host else { return }
        selected = host
    }

    // Keep the explicit request separate from a plain selection. A stale
    // button must never upgrade a selection to a request during readback.
    func requestSaved(_ host: String) {
        guard !ended, selected == nil, access.host == host, bookmark.state == .saved else { return }
        selected = host
        request()
    }

    private func perform(_ operation: @escaping @MainActor (ListenerVisit) async -> Void) {
        guard !ended, !busy, !browsing, !refused, let selected, selected == access.host else { return }
        busy = true
        work = Task { [weak self] in
            guard let self, !self.ended, !Task.isCancelled else { return }
            await operation(self)
            self.busy = false
            self.work = nil
        }
    }

    func request() {
        perform { visit in
            guard case .idle = visit.access.state else { return }
            await visit.access.request()
        }
    }

    func connect(_ preview: ListenerReceipt) {
        perform { visit in
            let now = Date().timeIntervalSince1970
            guard case .approved = visit.access.state, let current = visit.access.receipt,
                  now >= Double(current.issued), now < Double(current.expires),
                  current.issued == preview.issued, current.client == preview.client,
                  current.generation == preview.generation, current.host == visit.selected,
                  current.host == preview.host, current.port == preview.port,
                  current.server == preview.server, current.library == preview.library,
                  current.session == preview.session, current.expires == preview.expires,
                  let channel = visit.access.take() else {
                visit.refused = true
                visit.access.cancel()
                return
            }
            visit.browsing = true
            await visit.remote.connect(channel, label: current.host + " · " + current.library)
        }
    }

    func end() {
        guard !ended else { return }
        ended = true
        work?.cancel()
        work = nil
        bookmark.close()
        remote.stop()
        access.cancel()
        local.leaveListener()
    }
}

struct ListenerConnect: View {
    let visit: ListenerVisit
    let close: () -> Void
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(spacing: 0) {
            if visit.browsing {
                ListenerShelf(player: visit.remote, disconnect: close)
            } else {
                Button("Back to library", systemImage: "chevron.left", action: close)
                    .buttonStyle(.plain).font(.headline).foregroundStyle(citrus)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 22).padding(.vertical, 8)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("listener.close")
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Listen from a server").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        if let host = visit.access.host {
                            if let selected = visit.selected {
                                label("Selected server", selected)
                                if visit.refused || host != selected { failure }
                                else { actions }
                            } else if visit.bookmark.state == .saved {
                                label("Saved server", host)
                                Text("Request read-only access for one session. Your queue stays on this device.")
                                action("Request approval", id: "listener.saved.request") { visit.requestSaved(host) }
                                savedChoice
                            } else {
                                savedChoice
                                Text("Choose a server to request access. Your queue stays on this device.")
                                Button { visit.choose(host) } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(verbatim: host).font(.headline)
                                        Text("Select server")
                                            .font(.subheadline.bold()).foregroundStyle(citrus)
                                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("listener.choose")
                                .disabled(visit.bookmark.state == .idle || visit.bookmark.state == .working)
                            }
                        } else {
                            savedChoice
                            Text("No server configured").font(.title2.bold()).foregroundStyle(citrus)
                            Text("This build needs an approved server configuration for this device. " +
                                 "Return to your library to play saved recordings.")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
                        .disabled(visit.busy || scene != .active)
                }
            }
        }
        .foregroundStyle(paper).tint(citrus).background(ink.ignoresSafeArea()).preferredColorScheme(.dark)
        #if os(iOS)
        .onAppear { visit.bookmark.load() }
        #endif
        .onChange(of: scene) { if scene != .active { close() } }
        #if os(macOS)
        .frame(minWidth: 300, idealWidth: 390, minHeight: 380, idealHeight: 510)
        #endif
    }

    private func label(_ heading: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(heading).font(.caption.bold()).foregroundStyle(citrus)
            Text(verbatim: text).font(.headline)
        }.accessibilityElement(children: .combine)
    }

    private var failure: some View {
        Text("Approval unavailable. Return to your library and choose the server again for a fresh request.")
    }

    @ViewBuilder private var savedChoice: some View {
        switch visit.bookmark.state {
        case .idle, .closed: EmptyView()
        case .working: ProgressView("Checking server choice")
        case .empty, .forgotten:
            if visit.bookmark.state == .forgotten {
                Text("Server choice removed from this device.")
                    .accessibilityIdentifier("bookmark.removed")
            }
            if visit.selected != nil {
                Text("Mark this server so you can recognize it next time. Each visit needs approval.")
                preference("Remember server", id: "bookmark.save", visit.bookmark.remember)
            }
        case .saved, .different, .unavailable:
            switch visit.bookmark.state {
            case .saved:
                Text("Saved on this device · Approval required").font(.headline)
                    .accessibilityIdentifier("bookmark.saved")
            case .different:
                Text("The saved server is unavailable in this configuration.")
            default:
                Text("Could not verify the saved server choice.")
            }
            Text("Forgetting removes the choice here. It does not revoke access on the server.")
            preference("Forget server", id: "bookmark.forget", visit.bookmark.forget)
        }
    }

    private func preference(_ title: String, id: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.headline).foregroundStyle(citrus)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }

    @ViewBuilder private var actions: some View {
        switch visit.access.state {
        case .idle:
            Text("Request read-only access for one session. You choose when to connect and what to play.")
            action("Request approval", id: "listener.request", visit.request)
                .disabled(visit.bookmark.state == .working)
            savedChoice
        case .preparing:
            ProgressView("Preparing request")
        case .waiting:
            ProgressView("Waiting for approval").accessibilityIdentifier("listener.waiting")
            Text("Keep MPX open. Review the library and expiry here when approval arrives.")
        case .approved:
            if let receipt = visit.access.receipt, receipt.host == visit.selected {
                label("Approved library", receipt.library)
                let expiry = Date(timeIntervalSince1970: Double(receipt.expires))
                VStack(alignment: .leading, spacing: 16) {
                    Text("Access ends at \(expiry.formatted(date: .omitted, time: .standard))")
                        .monospacedDigit()
                    Text("Keep MPX open while listening. Leaving the app ends this session.")
                    action("Connect and browse", id: "listener.connect") { visit.connect(receipt) }
                }
            } else { failure }
        case .failed:
            failure
        }
    }

    private func action(_ title: String, id: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.headline).foregroundStyle(ink).padding(.horizontal, 18).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(citrus, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }
}
