// Test-only two-process exercise. The product has no launch-argument override.
#if os(iOS)
import SwiftUI
import Foundation

@main
struct MPXOfflineTest: App {
    @ViewState private var started = false
    @ViewState private var status = "Checking local files"
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 18) {
                Text("MPX · Offline test").font(.headline)
                Text(status).font(.title3.bold())
            }.padding().task {
                guard !started else { return }
                started = true
                let arguments = Array(CommandLine.arguments.dropFirst())
                guard arguments.count == 2, ["--mpx-stage", "--mpx-resume"].contains(arguments[0]),
                      let id = UUID(uuidString: arguments[1]) else {
                    status = "Choose an offline test phase and a fresh test run in Xcode."
                    return
                }
                let resume = arguments[0] == "--mpx-resume"
                do {
                    let result = try await Task.detached(priority: .utility) {
                        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                                 appropriateFor: nil, create: true)
                        return try OfflineRun(caches: caches, id: id).run(resuming: resume)
                    }.value
                    status = result == "pass" ? "Offline checks passed" : "Staged for restart"
                } catch { status = "Offline checks incomplete" }
            }
        }
    }
}
#endif
