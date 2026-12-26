import Foundation

// The stage report is also the sole checkpoint authorizing a resume. A
// started or failed report never names a completed transfer for any run.
struct OfflineRun {
    enum Failure: Error { case phase }
    let caches: URL
    let id: UUID

    var report: URL { caches.appendingPathComponent("mpx-offline.txt") }
    var root: URL { caches.appendingPathComponent("mpx-offline-" + id.uuidString, isDirectory: true) }

    private func header(_ resume: Bool) -> String {
        let phase = resume ? "resume" : "stage"
        return "MPX synthetic offline trial v1 phase=\(phase) run=\(id.uuidString)\n"
    }

    private func committed() -> Bool {
        let fd = open(report.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size > 0, info.st_size < 1024,
              let data = try? input.read(upToCount: 1024), data.count == info.st_size,
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.hasPrefix(header(false)) && text.hasSuffix("\nstatus=staged\n")
    }

    func run(resuming: Bool) throws -> String {
        let writer = try Library.Writer(Library(folder: caches))
        defer { withExtendedLifetime(writer) {} }
        let eligible = resuming && committed()
        let prefix = header(resuming)
        // This single replacement both retires the previous stage and
        // records the attempt, before any transfer or local edit starts.
        try Data((prefix + "status=started\n").utf8).write(to: report, options: .atomic)
        do {
            let stats: String
            let status: String
            if resuming {
                guard eligible else { throw Failure.phase }
                stats = try TransferChecks.finish(in: root) + "\n" + LocalChecks.run()
                status = "pass"
            } else {
                guard mkdir(root.path, 0o700) == 0 else { throw Failure.phase }
                stats = try TransferChecks.begin(in: root)
                status = "staged"
            }
            try Data((prefix + stats + "\nstatus=" + status + "\n").utf8).write(to: report, options: .atomic)
            return status
        } catch {
            try? Data((prefix + "status=failed\n").utf8).write(to: report, options: .atomic)
            throw error
        }
    }
}
