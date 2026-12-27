import CryptoKit
import Darwin
import Foundation
import Observation

/// A display hint only. Neither the destination nor an approval can be
/// reconstructed from the record. Only the installed policy supplies the destination.
struct ServerBookmark: Equatable, Sendable {
    fileprivate let bytes: Data

    init(host: String, approval: Data) {
        // Installed DNS names contain no NUL and the approval point is fixed width.
        let input = Data("MPX\0listen\0bookmark-v1\0".utf8) + Data(host.utf8) + Data([0]) + approval
        bytes = Data([1]) + Data(SHA256.hash(data: input))
    }

    fileprivate init(record: Data) throws {
        guard record.count == 33, record.first == 1 else { throw LocalError.file }
        bytes = record
    }
}

/// One private, optional record. All app callers use the same serial queue.
/// A partial write is never a saved choice. Reading an empty installation
/// creates no files, even when there is no policy in this build.
struct ListenerBookmarkStore: Sendable {
    private let folder: URL
    private let saved = "choice"
    private let pending = "pending"

    init(base: URL) {
        folder = base.appendingPathComponent("MPX Server Choice", isDirectory: true)
    }

    private func directory(create: Bool = false) throws -> Int32? {
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(folder.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        if !create && fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalError.file }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw LocalError.file
        }
        return fd
    }

    private func exclude(_ location: URL) throws {
        var url = location
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try url.setResourceValues(flags)
        try checkExclusion(location)
    }

    private func checkExclusion(_ location: URL) throws {
        let url = URL(fileURLWithPath: location.path)
        guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw LocalError.file }
    }

    private func load(_ dir: Int32, _ name: String) throws -> ServerBookmark? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalError.file }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_size == 33 else { throw LocalError.file }
        let url = folder.appendingPathComponent(name)
        #if os(iOS)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.protectionKey] as? FileProtectionType == .complete else { throw LocalError.file }
        #endif
        try checkExclusion(folder)
        try checkExclusion(url)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.read(upToCount: 34) else { throw LocalError.file }
        return try ServerBookmark(record: data)
    }

    private func remove(_ dir: Int32, _ name: String) throws {
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw LocalError.file
        }
        guard info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
              unlinkat(dir, name, 0) == 0 else { throw LocalError.file }
    }

    func read() throws -> ServerBookmark? {
        guard let fd = try directory() else { return nil }
        defer { close(fd) }
        try remove(fd, pending)
        return try load(fd, saved)
    }

    func save(_ value: ServerBookmark) throws {
        guard let fd = try directory(create: true) else { throw LocalError.file }
        defer { close(fd) }
        try exclude(folder)
        guard try load(fd, saved) == nil else { throw LocalError.file }
        try remove(fd, pending)
        let url = folder.appendingPathComponent(pending)
        defer { try? remove(fd, pending) }
        try value.bytes.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
        guard fchmodat(fd, pending, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else { throw LocalError.file }
        try exclude(url)
        guard try load(fd, pending) == value,
              renameatx_np(fd, pending, fd, saved, UInt32(RENAME_EXCL)) == 0 else { throw LocalError.file }
        do {
            guard try load(fd, saved) == value else { throw LocalError.file }
        } catch {
            try remove(fd, saved)
            throw error
        }
    }

    func forget() throws {
        guard let fd = try directory() else { return }
        defer { close(fd) }
        try remove(fd, saved)
        try remove(fd, pending)
        guard try load(fd, saved) == nil else { throw LocalError.file }
    }
}

@MainActor @Observable
final class ListenerBookmark {
    enum State { case idle, working, empty, saved, different, unavailable, forgotten, closed }
    private(set) var state = State.idle
    private static let files = DispatchQueue(label: "MPX server choice", qos: .userInitiated)
    private let store: ListenerBookmarkStore
    private let configured: ServerBookmark?

    init(configured: ServerBookmark?, base: URL = .applicationSupportDirectory) {
        self.configured = configured
        store = ListenerBookmarkStore(base: base)
    }

    func load() {
        guard state == .idle else { return }
        submit { [store, configured] in
            guard let saved = try store.read() else { return .empty }
            return saved == configured ? .saved : .different
        }
    }

    func remember() {
        guard let configured, state == .empty || state == .forgotten else { return }
        submit { [store] in
            try store.save(configured)
            return .saved
        }
    }

    func forget() {
        guard state == .saved || state == .different || state == .unavailable else { return }
        submit { [store] in
            try store.forget()
            return .forgotten
        }
    }

    // Enqueue synchronously in tap order, even across sheets. An explicit
    // save or removal may finish after dismissal. A new sheet reads after
    // it and a late completion cannot update the dismissed sheet.
    private func submit(_ operation: @escaping @Sendable () throws -> State) {
        state = .working
        Self.files.async { [weak self] in
            let result = (try? operation()) ?? .unavailable
            Task { @MainActor [weak self] in
                guard self?.state == .working else { return }
                self?.state = result
            }
        }
    }

    func close() { state = .closed }
}
