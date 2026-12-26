import SwiftUI

@main
struct MPX: App {
    @ViewState private var player: Player?
    @ViewState private var failed = false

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
            if let player { Shelf(player: player) }
            else if failed {
                Text("Cannot restore the local library. The saved session was left untouched.").padding()
            } else { ProgressView("Opening library") }
        }.task {
            guard player == nil else { return }
            do {
                let (library, saved) = try await Task.detached {
                    let library = try Library.local()
                    return (library, try library.restore())
                }.value
                let session = try Player(library: library, saved: saved)
                #if os(iOS)
                session.installControls()
                #endif
                player = session
            } catch { failed = true }
        }
    }
}
