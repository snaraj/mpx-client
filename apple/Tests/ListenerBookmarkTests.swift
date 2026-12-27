import CryptoKit
import Foundation

enum ListenerBookmarkTests {
    static func run() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: base) }
        let folder = base.appendingPathComponent("MPX Server Choice", isDirectory: true)
        let choice = folder.appendingPathComponent("choice")
        let pending = folder.appendingPathComponent("pending")
        let store = ListenerBookmarkStore(base: base)
        let host = "listen.example.invalid"
        let point = Data([4]) + Data(repeating: 7, count: 64)
        let original = ServerBookmark(host: host, approval: point)
        let moved = ServerBookmark(host: "other.example.invalid", approval: point)
        let rotated = ServerBookmark(host: host, approval: Data(point.dropLast()) + Data([8]))

        func expect(_ value: ServerBookmark?) throws {
            let actual = try ListenerBookmarkStore(base: base).read()
            precondition(actual == value)
        }
        func invalid(_ line: UInt = #line, _ operation: () throws -> Void) throws {
            do { try operation(); preconditionFailure("Unexpected bookmark acceptance at line \(line)") }
            catch LocalError.file { }
        }

        try expect(nil)
        try store.forget()
        precondition(!files.fileExists(atPath: folder.path))
        try store.save(original)
        try expect(original)
        let record = try Data(contentsOf: choice)
        let fields = ["MPX", "listen", "bookmark-v1", host, ""].joined(separator: "\0")
        precondition(record == Data([1]) + Data(SHA256.hash(data: Data(fields.utf8) + point)))
        precondition(moved != original && rotated != original)
        for duplicate in [original, moved, rotated] {
            try invalid { try store.save(duplicate) }
            try expect(original)
        }

        for (url, mode) in [(folder, 0o700), (choice, 0o600)] {
            let permissions = try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            precondition(permissions?.intValue == mode && excluded == true)
            try files.setAttributes([.posixPermissions: mode | 0o040], ofItemAtPath: url.path)
            try invalid { _ = try store.read() }
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        // A torn pending write cannot replace a committed choice. Even a complete
        // pending record without a committed choice must be discarded on reopen.
        try Data([1]).write(to: pending, options: .withoutOverwriting)
        try expect(original)
        precondition(!files.fileExists(atPath: pending.path))
        try files.moveItem(at: choice, to: pending)
        try expect(nil)
        precondition(!files.fileExists(atPath: pending.path))

        // A valid, private target isolates link refusal from mode and format checks.
        let other = folder.appendingPathComponent("unrelated")
        try store.save(original)
        try files.moveItem(at: choice, to: other)
        for url in [choice, pending] {
            try files.createSymbolicLink(at: url, withDestinationURL: other)
            try invalid { _ = try store.read() }
            try invalid { try store.forget() }
            try files.removeItem(at: url)
        }
        try store.save(original)
        let link = base.appendingPathComponent("link")
        try files.linkItem(at: choice, to: link)
        try invalid { _ = try store.read() }
        try invalid { try store.forget() }
        try files.removeItem(at: link)
        try expect(original)

        for bad in [Data([2]) + record.dropFirst(), Data(record.dropLast()), record + Data([0])] {
            let file = try FileHandle(forWritingTo: choice)
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: bad)
            try file.close()
            try invalid { _ = try store.read() }
            try invalid { try store.save(rotated) }
            try store.forget()
            try expect(nil)
            try store.save(original)
        }
        try store.forget()
        try store.forget()
        try expect(nil)
        let remaining = try files.contentsOfDirectory(atPath: folder.path)
        let untouched = try Data(contentsOf: other)
        precondition(remaining == ["unrelated"] && untouched == record)
        print("PASS 33-byte bookmark, no replacement, pending cleanup, file modes, links and corruption")
    }

    @MainActor static func presentation() async throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: base) }
        let host = "listen.example.invalid"
        let point = Data([4]) + Data(repeating: 7, count: 64)
        let identity = ServerBookmark(host: host, approval: point)
        let moved = ServerBookmark(host: "other.example.invalid", approval: point)
        let rotated = ServerBookmark(host: host, approval: Data(point.dropLast()) + Data([8]))

        func check(_ model: ListenerBookmark, _ expected: ListenerBookmark.State) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while model.state == .working && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(2))
            }
            precondition(model.state == expected)
        }
        func open(_ configuration: ServerBookmark?, _ expected: ListenerBookmark.State) async throws -> ListenerBookmark {
            let model = ListenerBookmark(configured: configuration, base: base)
            model.load()
            try await check(model, expected)
            return model
        }

        let dismissed = ListenerBookmark(configured: identity, base: base)
        dismissed.load()
        dismissed.close()
        let first = try await open(identity, .empty)
        precondition(dismissed.state == .closed)
        let untouched = try files.contentsOfDirectory(atPath: base.path)
        precondition(untouched.isEmpty)
        first.remember()
        first.close()
        let second = try await open(identity, .saved)
        precondition(first.state == .closed)
        second.close()
        for policy in [moved, rotated, nil] {
            let other = try await open(policy, .different)
            other.remember()
            precondition(other.state == .different)
            other.close()
        }
        let unconfigured = try await open(nil, .different)
        unconfigured.forget()
        unconfigured.close()
        let empty = try await open(nil, .empty)
        empty.remember()
        precondition(empty.state == .empty && unconfigured.state == .closed)
        empty.close()
        let latest = try await open(rotated, .empty)
        latest.remember()
        try await check(latest, .saved)
        latest.close()
        let url = base.appendingPathComponent("MPX Server Choice/choice")
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 1)
        try file.close()
        let damaged = try await open(rotated, .unavailable)
        damaged.forget()
        try await check(damaged, .forgotten)
        precondition(!files.fileExists(atPath: url.path))
        damaged.close()
        print("PASS remembered server, changed name, rotated approval, no policy and dismissed preferences")
    }
}
