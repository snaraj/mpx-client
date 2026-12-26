#if os(macOS)
import Darwin
import Foundation

/// Manual, synthetic qualification only. The caller verifies the signed
/// executable, its digest and the disposable catalog before construction.
/// Never link the child launcher into the player or accept launch arguments
/// from a server. Every payload must match an independent local reference.
final class ScopedObserver: ListenerChannel, @unchecked Sendable {
    private enum Failure: Error { case closed }
    private struct Request: Decodable {
        enum Operation: String, Decodable { case capabilities, state, search, detail, read_binary }
        let op: Operation
        let `protocol`: Int
        let session, offset, count: Int?
    }
    private struct Acknowledgement: Decodable { let ok: Bool }

    let server: UInt64
    let library: String
    let session: UInt8 = 2
    private let expected: Data
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let expiry = ContinuousClock.now.advanced(by: .seconds(300))
    private var timer: Task<Void, Never>?

    // Exactly one worker owns both descriptors until its exchange returns.
    // Cancellation never waits for that worker, the child or the lock on I/O.
    private let lock = NSLock()
    private var live = true
    private var busy = false
    private var handlers: [@Sendable () -> Void] = []
    private var counts = (replies: 0, ranges: 0, payloadBytes: 0)
    var metrics: (replies: Int, ranges: Int, payloadBytes: Int) { lock.withLock { counts } }
    var active: Bool { lock.withLock { live && .now < expiry } }

    init(server: UInt64, library: String, executable: URL, catalog: URL, expected: Data) throws {
        guard server != 0, (1...64).contains(library.utf8.count), !library.hasPrefix("-"),
              library.utf8.allSatisfy({ "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-".utf8.contains($0) }),
              executable.lastPathComponent == "MPX", [executable, catalog].allSatisfy({
                  $0.isFileURL && ($0.host()?.isEmpty ?? true) && $0.path.hasPrefix("/") && !$0.path.contains("\0")
              }),
              [705644, 705656].contains(expected.count), expected.suffix(705600).allSatisfy({ $0 == 0 })
        else { throw Failure.closed }
        self.server = server
        self.library = library
        self.expected = expected
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.closed }
        child.executableURL = executable
        child.arguments = ["listener", catalog.path, library, "2", "300"]
        child.environment = [:]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] _ in self?.cancel() }
        do { try child.run() } catch { throw Failure.closed }
        timer = Task.detached { [weak self, expiry] in
            do { try await Task.sleep(until: expiry, clock: .continuous) } catch { return }
            self?.cancel()
        }
    }

    deinit {
        timer?.cancel()
        cancel()
    }

    func onRetire(_ handler: @escaping @Sendable () -> Void) {
        let registered = lock.withLock {
            guard live, .now < expiry else { return false }
            handlers.append(handler)
            return true
        }
        if !registered { handler() }
    }

    func cancel() {
        let (close, callbacks) = lock.withLock {
            let close = live && !busy
            live = false
            defer { handlers.removeAll() }
            return (close, handlers)
        }
        if close { closePipes() }
        for callback in callbacks { callback() }
    }

    private func closePipes() {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
    }

    func exchange(_ request: Data, limit: Int) throws -> Data {
        let acquired = lock.withLock {
            guard live, !busy else { return false }
            busy = true
            return true
        }
        guard acquired else { cancel(); throw Failure.closed }
        defer {
            let close = lock.withLock { busy = false; return !live }
            if close { closePipes() }
        }
        do {
            guard (2...65536).contains(request.count), request.last == 10,
                  !request.dropLast().contains(10), !request.contains(13), !request.contains(0),
                  (2...16_777_216).contains(limit) else { throw Failure.closed }
            let query = try JSONDecoder().decode(Request.self, from: request)
            guard query.protocol == 1, query.op != .state || query.session == 2 else { throw Failure.closed }
            let deadline = min(expiry, ContinuousClock.now.advanced(by: .seconds(query.op == .detail ? 125 : 30)))
            var payload = 0
            let offset = query.offset ?? -1
            if query.op == .read_binary {
                guard offset >= 0, offset < expected.count, let count = query.count,
                      (1...1_048_576).contains(count) else { throw Failure.closed }
                payload = min(count, expected.count - offset)
                guard limit >= 8 + payload + 1 else { throw Failure.closed }
            }
            try requireIdle()
            try send(request, deadline)
            let reply = try receive(limit, payload, deadline)
            try requireIdle()
            if payload > 0 {
                guard reply[8..<(8 + payload)].elementsEqual(expected.dropFirst(offset).prefix(payload))
                    else { throw Failure.closed }
            } else {
                guard try JSONDecoder().decode(Acknowledgement.self, from: reply).ok else { throw Failure.closed }
            }
            try lock.withLock {
                guard live, .now < deadline else { throw Failure.closed }
                counts.replies += 1
                if payload > 0 { counts.ranges += 1; counts.payloadBytes += payload }
            }
            return reply
        } catch {
            cancel()
            throw Failure.closed
        }
    }

    // A second reply cannot become the answer to a future request.
    private func requireIdle() throws {
        var item = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 0) == 0 else { throw Failure.closed }
    }

    private func wait(_ fd: Int32, _ events: Int16, _ deadline: ContinuousClock.Instant) throws {
        var item = pollfd(fd: fd, events: events, revents: 0)
        while active && .now < deadline {
            let ready = poll(&item, 1, 20)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready == 1, item.revents == events, active, .now < deadline else { break }
            return
        }
        throw Failure.closed
    }

    private func send(_ bytes: Data, _ deadline: ContinuousClock.Instant) throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw Failure.closed }
            var written = 0
            while written < raw.count {
                try wait(fd, Int16(POLLOUT), deadline)
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw Failure.closed }
                written += n
            }
        }
    }

    private func receive(_ limit: Int, _ payload: Int, _ deadline: ContinuousClock.Instant) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        let trailer = payload == 0 ? 0 : 8 + payload
        let bound = payload == 0 ? limit : min(limit, trailer + 512)
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: min(16384, bound))
        while reply.count < bound {
            try wait(fd, Int16(POLLIN), deadline)
            let start = reply.count
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, bound - start)) }
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw Failure.closed }
            reply.append(contentsOf: chunk.prefix(n))
            if payload > 0 {
                guard reply.first == 0 else { throw Failure.closed }
                if start < 8 && reply.count >= 8 {
                    guard reply.starts(with: [0, 77, 80, 88]),
                          reply[4..<8].reduce(0, { ($0 << 8) | Int($1) }) == payload else { throw Failure.closed }
                }
            }
            guard reply.count > trailer else { continue }
            let suffix = reply[max(start, trailer)...]
            guard !suffix.contains(13), !suffix.contains(0) else { throw Failure.closed }
            if let lf = suffix.firstIndex(of: 10) {
                guard lf == reply.endIndex - 1 else { throw Failure.closed }
                return reply
            }
        }
        throw Failure.closed
    }
}
#endif
