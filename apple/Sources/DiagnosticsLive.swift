#if os(macOS)
import Darwin
import Foundation

/// The launcher donates a dedicated anonymous pipe. Do not open paths,
/// attach to sockets or use the app's standard streams. A single bounded
/// write either transfers a complete line or fails without waiting.
final class LivePipe {
    enum Outcome { case sent, full, closed }
    private let fd: Int32

    init?(_ descriptor: Int32) {
        guard descriptor >= 3 else { return nil }
        var info = stat()
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, flags & O_ACCMODE == O_WRONLY,
              fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
              info.st_dev == 0, info.st_nlink == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0, fcntl(descriptor, F_GETNOSIGPIPE) == 1,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        fd = descriptor
    }

    deinit { close(fd) }

    func send(_ line: String) -> Outcome {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, flags & O_NONBLOCK != 0, fcntl(fd, F_GETNOSIGPIPE) == 1 else { return .closed }
        var text = line
        return text.withUTF8 { bytes in
            guard (1...512).contains(bytes.count) else { return .closed }
            let written = Darwin.write(fd, bytes.baseAddress, bytes.count)
            if written == bytes.count { return .sent }
            if written == -1, errno == EAGAIN || errno == EINTR { return .full }
            return .closed
        }
    }
}

/// Main-actor only, outside the render and range workers. No queue,
/// historical replay, retry, consumer command or client identity.
@MainActor @Observable final class LiveEvidence {
    enum State { case unavailable, ready, sharing, ended }
    private(set) var state = State.unavailable
    @ObservationIgnored private var pipe: LivePipe?
    @ObservationIgnored private var start = ContinuousClock.now
    @ObservationIgnored private var remaining = 0
    @ObservationIgnored private var window = 0
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var operations = [Int: Int]()
    @ObservationIgnored private(set) var dropped = 0

    func prepare(_ arguments: [String]) {
        let prefix = "--diagnostics-fd="
        guard state == .unavailable, arguments.count == 1, arguments[0].hasPrefix(prefix),
              let fd = Int32(arguments[0].dropFirst(prefix.count)),
              arguments[0] == prefix + String(fd), let sink = LivePipe(fd) else { return }
        pipe = sink
        state = .ready
    }

    fileprivate static let prefix = "{\"v\":1,\"src\":\"client\",\"seq\":"

    func grant(at now: ContinuousClock.Instant) {
        guard state == .ready else { return }
        start = now
        remaining = 32
        guard pipe?.send(Self.prefix + "0,\"ms\":0,\"op\":0,\"event\":\"live.begin\"}\n") == .sent
        else { finish(); return }
        state = .sharing
    }

    private func finish() {
        pipe = nil
        operations.removeAll()
        state = .ended
    }

    func revoke(at now: ContinuousClock.Instant) {
        guard state == .sharing else { return }
        let elapsed = min(120_000, RangeClock.milliseconds(start.duration(to: now)))
        let end = Self.prefix + "\(sequence + 1),\"ms\":\(elapsed),\"op\":0,\"event\":\"live.end\","
        _ = pipe?.send(end + "\"writer_dropped\":\(dropped)}\n")
        finish()
    }

    func expire(at now: ContinuousClock.Instant) {
        if state == .sharing && now >= start + .seconds(120) { revoke(at: now) }
    }

    func publish(_ record: PlaybackRecord) {
        expire(at: record.time)
        guard state == .sharing, record.time >= start else { return }
        sequence += 1
        let elapsed = record.elapsed(from: start)
        if elapsed / 1000 != window {
            window = elapsed / 1000
            remaining = 32
        }
        guard remaining > 0 else { dropped += 1; return }
        remaining -= 1
        // At most 32 new attempts per second for 120 seconds. Stop
        // earlier on unusually frequent selections to cap the ID table.
        if operations[record.op] == nil {
            guard operations.count < 512 else { dropped += 1; revoke(at: record.time); return }
            operations[record.op] = operations.count + 1
        }
        guard let operation = operations[record.op], let pipe else { finish(); return }
        let line = Self.prefix + "\(sequence),\"ms\":\(elapsed),\"op\":\(operation),"
        switch pipe.send(line + record.fields + ",\"writer_dropped\":\(dropped)}\n") {
        case .sent: break
        case .full: dropped += 1
        case .closed: dropped += 1; finish()
        }
    }
}
#endif
