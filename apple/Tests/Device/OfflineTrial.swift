// Test-only two-process exercise. The product has no launch-argument override.
#if os(iOS)
import SwiftUI
import Foundation

private enum OfflineTrial {
    enum Failure: Error { case phase }

    static func run(resuming: Bool) throws -> String {
        let manager = FileManager.default
        let caches = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let report = caches.appendingPathComponent("mpx-offline.txt")
        let marker = caches.appendingPathComponent("mpx-offline-pending")
        let phase = resuming ? "resume" : "stage"
        let header = "MPX synthetic offline trial v1 phase=\(phase)\n"
        try Data((header + "status=started\n").utf8).write(to: report, options: .atomic)
        do {
            let stats: String
            let result: String
            if resuming {
                let attributes = try manager.attributesOfItem(atPath: marker.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      (attributes[.size] as? NSNumber)?.intValue == 36,
                      let id = UUID(uuidString: try String(contentsOf: marker, encoding: .utf8)) else {
                    throw Failure.phase
                }
                let root = caches.appendingPathComponent("mpx-offline-" + id.uuidString, isDirectory: true)
                guard try manager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory
                    else { throw Failure.phase }
                // Consume the pending run before work. A failed run needs a fresh stage.
                try manager.removeItem(at: marker)
                stats = try TransferChecks.finish(in: root) + "\n" + LocalChecks.run()
                result = "pass"
            } else {
                // A failed new stage must never resume an earlier run.
                try Data().write(to: marker, options: .atomic)
                let id = UUID()
                let root = caches.appendingPathComponent("mpx-offline-" + id.uuidString, isDirectory: true)
                try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
                stats = try TransferChecks.begin(in: root)
                try Data(id.uuidString.utf8).write(to: marker, options: .atomic)
                result = "staged"
            }
            try Data((header + stats + "\nstatus=" + result + "\n").utf8).write(to: report, options: .atomic)
            return result
        } catch {
            try? Data((header + "status=failed\n").utf8).write(to: report, options: .atomic)
            throw error
        }
    }
}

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
                let resume = CommandLine.arguments.contains("--mpx-resume")
                do {
                    let result = try await Task.detached(priority: .utility) {
                        try OfflineTrial.run(resuming: resume)
                    }.value
                    status = result == "pass" ? "Offline checks passed" : "Staged for restart"
                } catch { status = "Offline checks incomplete" }
            }
        }
    }
}
#endif
