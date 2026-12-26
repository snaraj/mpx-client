import Foundation

/// One authenticated, read-only grant. A channel never reconnects, changes
/// source or replays a request. The transport must authenticate each range
/// independently of its trailer, frame exactly one reply within the limit
/// and enforce a deadline. These calls run on a dedicated serial queue.
/// cancel() and retirement delivery must never wait for that queue.
protocol ListenerChannel: AnyObject, Sendable {
    var server: UInt64 { get }
    var library: String { get }
    var session: UInt8 { get }
    var active: Bool { get }
    func exchange(_ request: Data, limit: Int) throws -> Data
    func onRetire(_ handler: @escaping @Sendable () -> Void)
    func cancel()
}

struct ListenerWorker: Sendable {
    private let queue = DispatchQueue(label: "MPX listener", qos: .userInitiated)

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

/// At most one in-flight exchange and one successor per recording. A
/// pause or seek invalidates the current attempt without relabelling a
/// reply or queuing work behind every intermediate slider position.
private final class BlockReads: @unchecked Sendable {
    private struct Job: Sendable {
        let attempt: UUID
        let operation: @Sendable () throws -> [UInt8]
        let result: CheckedContinuation<[UInt8], Error>
    }
    private let queue = DispatchQueue(label: "MPX ranges", qos: .userInitiated)
    private let lock = NSLock()
    private var current = UUID()
    private var pending: Job?
    private var running = false

    var attempt: UUID { lock.withLock { current } }

    func invalidate() {
        let old = lock.withLock {
            current = UUID()
            defer { pending = nil }
            return pending
        }
        old?.result.resume(throwing: CancellationError())
    }

    func run(_ attempt: UUID, _ operation: @escaping @Sendable () throws -> [UInt8]) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { result in
            let job = Job(attempt: attempt, operation: operation, result: result)
            let rejected = lock.withLock {
                guard current == attempt, pending == nil else { return true }
                pending = job
                if !running {
                    running = true
                    queue.async { self.drain() }
                }
                return false
            }
            if rejected { result.resume(throwing: CancellationError()) }
        }
    }

    private func take() -> Job? {
        lock.withLock {
            defer { pending = nil }
            if pending == nil { running = false }
            return pending
        }
    }

    private func drain() {
        while let job = take() {
            let result = Result {
                guard attempt == job.attempt else { throw CancellationError() }
                let bytes = try job.operation()
                guard attempt == job.attempt else { throw CancellationError() }
                return bytes
            }
            job.result.resume(with: result)
        }
    }
}

/// The decoder borrows this object only inside a synchronous Rust call.
/// The same channel and immutable detail own both the probe and every read.
final class ListenerRecording: Sendable {
    let row: ListenerRow
    let bytes: UInt64
    private let channel: any ListenerChannel
    private let server: UInt64
    private let library: String
    private let session: UInt8
    private let track: String
    private let digest: String
    private let reads = BlockReads()
    var attempt: UUID { reads.attempt }
    func cancelPending() { reads.invalidate() }

    init(channel: any ListenerChannel, row: ListenerRow, track: String, digest: String, bytes: UInt64) {
        self.channel = channel
        self.row = row
        self.server = channel.server
        self.library = channel.library
        self.session = channel.session
        self.track = track
        self.digest = digest
        self.bytes = bytes
    }

    var active: Bool {
        channel.active && channel.server == server && channel.library == library && channel.session == session
    }

    private static let exchange: mpx_range_exchange = { context, offset, count, frame, capacity in
        guard let context, let frame else { return -1 }
        let recording = Unmanaged<ListenerRecording>.fromOpaque(context).takeUnretainedValue()
        return recording.exchange(offset, count, frame, capacity)
    }

    private func exchange(_ offset: UInt64, _ count: UInt32,
                          _ frame: UnsafeMutablePointer<UInt8>, _ capacity: UInt32) -> Int32 {
        guard active, (1...131072).contains(count), offset < bytes, UInt64(count) <= bytes - offset,
              (520...131592).contains(capacity) else { return -1 }
        // Both interpolated strings are lowercase hex, checked before probe.
        let request = #"{"count":\#(count),"offset":\#(offset),"op":"read_binary","protocol":1,"sha256":"\#(digest)","track":"\#(track)"}"#
        guard let reply = try? channel.exchange(Data((request + "\n").utf8), limit: Int(capacity)),
              active, (9...Int(capacity)).contains(reply.count) else { return -1 }
        reply.copyBytes(to: frame, count: reply.count)
        return Int32(reply.count)
    }

    func open() async throws -> ListenerStream {
        try await ListenerWorker().run { [self] in
            var layout = mpx_wave_layout()
            func hex(_ text: String, _ size: Int) -> Bool {
                text.utf8.count == size && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            guard active, !library.utf8.contains(0), hex(track, 32), hex(digest, 64),
                  mpx_stream_probe(server, library, track, digest, bytes,
                                   Unmanaged.passUnretained(self).toOpaque(), Self.exchange, &layout),
                  active, let format = try? Format(layout: layout), row.matches(format) else {
                channel.cancel()
                throw LocalError.format
            }
            return ListenerStream(recording: self, layout: layout, format: format)
        }
    }

    fileprivate func block(_ layout: mpx_wave_layout, frame: UInt64, capacity: Int, attempt: UUID) async throws -> [UInt8] {
        try await reads.run(attempt) { [self] in
            guard active, (1...115200).contains(capacity) else { throw LocalError.file }
            var layout = layout
            let stride = Int(layout.channels) * Int(layout.bits / 8)
            // C initializes the returned frames. Never publish any prefix on error.
            return try [UInt8](unsafeUninitializedCapacity: capacity) { data, initialized in
                let count = mpx_stream_read(server, library, track, digest, bytes,
                                            Unmanaged.passUnretained(self).toOpaque(), Self.exchange,
                                            &layout, frame, data.baseAddress, UInt32(capacity))
                guard active, count > 0, count <= capacity / stride else {
                    channel.cancel()
                    throw LocalError.file
                }
                initialized = Int(count) * stride
            }
        }
    }
}

struct ListenerStream: Sendable {
    let recording: ListenerRecording
    fileprivate let layout: mpx_wave_layout
    let format: Format

    func read(frame: UInt64, attempt: UUID) async throws -> [UInt8] {
        guard frame < format.frames else { throw LocalError.format }
        let stride = Int(format.channels) * Int(format.bits / 8)
        return try await recording.block(layout, frame: frame, capacity: Int(format.rate / 10) * stride, attempt: attempt)
    }
}
