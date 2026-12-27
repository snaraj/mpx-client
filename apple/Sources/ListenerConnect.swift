import Observation
import SwiftUI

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

    func check() {
        perform { visit in
            guard case .waiting = visit.access.state else { return }
            await visit.access.check()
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
            Button(visit.remote.connected ? "Disconnect and return" : "Back to library", action: close)
                .buttonStyle(.plain).font(.headline).foregroundStyle(citrus)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 8)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("listener.close")
            Divider()
            if visit.browsing {
                ListenerShelf(player: visit.remote)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Listen from a server").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        if visit.selected == nil { savedChoice }
                        if let host = visit.access.host {
                            if let selected = visit.selected {
                                label("Selected server", selected)
                                if visit.refused || host != selected { failure }
                                else { actions }
                            } else {
                                Text("Choose a server to request access. Your queue stays on this device.")
                                Button { visit.choose(host) } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(verbatim: host).font(.headline)
                                        Text(visit.bookmark.state == .saved ? "Select saved server" : "Select server")
                                            .font(.subheadline.bold()).foregroundStyle(citrus)
                                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("listener.choose")
                                .disabled(visit.bookmark.state == .idle || visit.bookmark.state == .working)
                            }
                        } else {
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
            Text("Waiting for approval").font(.title2.bold())
            Text("After the server operator approves this device, check for the signed approval here.")
            action("Check approval", id: "listener.check", visit.check)
        case .checking:
            ProgressView("Checking approval")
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
