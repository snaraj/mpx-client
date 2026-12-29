import SwiftUI

@main
struct MPX: App {
    @ViewState private var player: Player?
    @ViewState private var failure: String?

    #if os(macOS)
    init() {
        PlaybackJournal.shared.live.prepare(Array(CommandLine.arguments.dropFirst()))
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("MPX", id: "library") {
            content.frame(minWidth: 400, minHeight: 590)
        }.defaultSize(width: 510, height: 780)
        #else
        WindowGroup { content }
        #endif
    }

    var content: some View {
        Group {
            if let player { ListenerHome(player: player) }
            else if let failure {
                Text(failure).padding()
            } else { ProgressView("Opening library") }
        }.task {
            _ = IconSystem.device // The Dock shows the icon while the library opens.
            guard player == nil else { return }
            do {
                let library = try await Task.detached { try Library.local() }.value
                let session = try await Player.open(library)
                #if os(iOS)
                session.installControls()
                #endif
                player = session
            } catch LocalError.busy {
                failure = "This library is open in another MPX player. Close it and reopen this window."
            } catch {
                failure = "Cannot restore the local library. The saved session was left untouched."
            }
        }
    }
}
