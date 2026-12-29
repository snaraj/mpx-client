import Foundation

/// One authenticated, read-only grant. A channel never reconnects, changes
/// source or replays a request. The transport must authenticate each range
/// independently of its trailer, frame exactly one reply within the limit
/// and enforce a deadline. These calls run on a dedicated serial queue.
/// cancel() and retirement delivery must never wait for that queue.
protocol ListenerChannel: AnyObject, Sendable {
    var profile: ListenerProbe.Profile { get }
    var server: UInt64 { get }
    var library: String { get }
    var session: UInt8 { get }
    var active: Bool { get }
    func exchange(_ request: Data, limit: Int) throws -> Data
    func allowsOutput(_ duration: Duration) -> Bool
    func bind(track: String, digest: String, bytes: UInt64) throws
    func onRetire(_ handler: @escaping @Sendable () -> Void)
    func cancel()
}

extension ListenerChannel {
    // Existing isolated observer fixtures require all five original scopes.
    var profile: ListenerProbe.Profile { .observer }
    func allowsOutput(_ duration: Duration) -> Bool { active }
    func bind(track: String, digest: String, bytes: UInt64) throws {
        guard profile == .observer else { throw ListenerCatalogError.invalidReply }
    }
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
    private let flac: FlacBlocks?
    var attempt: UUID { flac?.attempt ?? reads.attempt }
    func cancelPending() {
        if let flac { flac.invalidate() } else { reads.invalidate() }
    }

    init(channel: any ListenerChannel, row: ListenerRow, track: String, digest: String, bytes: UInt64) {
        self.channel = channel
        self.row = row
        self.flac = row.mime == "audio/flac" ? FlacBlocks() : nil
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

    func admits(_ blocks: Int) -> Bool {
        (1...4).contains(blocks) && active && channel.allowsOutput(.milliseconds(100 * blocks))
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
            func hex(_ text: String, _ size: Int) -> Bool {
                text.utf8.count == size && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            do {
                guard active, row.playable, !library.utf8.contains(0), hex(track, 32), hex(digest, 64)
                    else { throw LocalError.format }
                let context = Unmanaged.passUnretained(self).toOpaque()
                var front: Data?
                let layout: ListenerStream.Layout
                let format: Format
                if flac != nil {
                    var compressed = mpx_flac_layout()
                    // The callback borrows a validated metadata prefix during
                    // this synchronous probe only. Decode after playback opens.
                    let opened = withUnsafeMutablePointer(to: &front) { box in
                        mpx_stream_flac_probe_front(server, library, track, digest, bytes,
                                                    context, Self.exchange, &compressed, box) { target, data, size in
                            guard let target, let data, (1...2_097_152).contains(size) else { return }
                            target.assumingMemoryBound(to: Data?.self).pointee = Data(bytes: data, count: Int(size))
                        }
                    }
                    guard opened else { throw LocalError.format }
                    layout = .flac(compressed)
                    format = try Format(flac: compressed)
                } else {
                    var wave = mpx_wave_layout()
                    guard mpx_stream_probe(server, library, track, digest, bytes,
                                           context, Self.exchange, &wave) else { throw LocalError.format }
                    layout = .wave(wave)
                    format = try Format(layout: wave)
                }
                guard active, row.matches(format) else { throw LocalError.format }
                return ListenerStream(recording: self, layout: layout, format: format, front: front)
            } catch {
                channel.cancel()
                throw error
            }
        }
    }

    /// All Rust callbacks borrow this object synchronously on the same
    /// serial producer. The attempt also covers reads that skip PCM on seek.
    private final class Decode {
        let source: ListenerRecording
        let sink: FlacBlocks.Sink
        init(_ source: ListenerRecording, _ sink: FlacBlocks.Sink) {
            self.source = source
            self.sink = sink
        }

        private(set) var withdrawn = false
        var live: Bool {
            if !sink.current { withdrawn = true }
            return !withdrawn && source.active
        }

        static let valid: mpx_flac_live = { context in
            guard let context else { return false }
            return Unmanaged<Decode>.fromOpaque(context).takeUnretainedValue().live
        }

        static let read: mpx_range_exchange = { context, offset, count, frame, capacity in
            guard let context, let frame else { return -1 }
            let job = Unmanaged<Decode>.fromOpaque(context).takeUnretainedValue()
            guard job.live else { return -1 }
            // Validate even a superseded reply before reusing this channel.
            // Rust checks the MPX1 frame, then checks liveness again before
            // consuming a PCM block or issuing another read.
            return job.source.exchange(offset, count, frame, capacity)
        }

        static let consume: mpx_flac_consume = { context, frame, bytes, count in
            guard let context, let bytes else { return false }
            let job = Unmanaged<Decode>.fromOpaque(context).takeUnretainedValue()
            guard job.live else { return false }
            let accepted = job.sink.write(frame: frame, bytes: bytes, count: count)
            return job.live && accepted
        }
    }

    fileprivate func decoded(_ layout: mpx_flac_layout, format: Format, frame: UInt64,
                             attempt: UUID) async throws -> [UInt8] {
        guard let flac, active else { throw LocalError.file }
        let bytes = try await flac.read(format, frame: frame, attempt: attempt, failed: { [channel] in
            channel.cancel()
        }) { [self] sink in
            let job = Decode(self, sink)
            var layout = layout
            return withExtendedLifetime(job) {
                guard job.live else { return false }
                let valid = mpx_stream_flac_decode(server, library, track, digest, self.bytes,
                                                   Unmanaged.passUnretained(job).toOpaque(), Decode.read,
                                                   &layout, frame, Decode.valid, Decode.consume)
                if !valid && !job.withdrawn { self.channel.cancel() }
                return valid && job.live
            }
        }
        guard flac.attempt == attempt, active else { throw CancellationError() }
        return bytes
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
    let selection = UUID()
    let recording: ListenerRecording
    fileprivate enum Layout: Sendable { case wave(mpx_wave_layout), flac(mpx_flac_layout) }
    fileprivate let layout: Layout
    let format: Format
    let front: Data?

    func read(frame: UInt64, attempt: UUID, batch: Bool = false) async throws -> [UInt8] {
        guard frame < format.frames else { throw LocalError.format }
        switch layout {
        case .wave(let wave):
            let stride = Int(format.channels) * Int(format.bits / 8)
            // Batch startup and read-ahead. Keep the same upper bound
            // as one 192 kHz stereo PCM24 quantum. Rust clips at the data end.
            let block = Int(format.rate / 10) * stride
            let blocks = batch ? min(4, 115_200 / block) : 1
            return try await recording.block(wave, frame: frame, capacity: block * blocks, attempt: attempt)
        case .flac(let flac):
            return try await recording.decoded(flac, format: format, frame: frame, attempt: attempt)
        }
    }
}

/// One blocking Rust decode per play attempt. One demand slot bridges to
/// Decoder.next() without blocking a Swift executor. A seek wakes the old
/// producer and replaces any queued successor before it can issue a read.
final class FlacBlocks: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MPX FLAC", qos: .userInitiated)
    private let condition = NSCondition()
    private var current = UUID()
    private var running = false
    private var pending: (@Sendable () -> Void)?
    private var waiter: CheckedContinuation<[UInt8], Error>?
    private var expected: UInt64?

    var attempt: UUID { condition.withLock { current } }

    @discardableResult
    func invalidate(_ key: UUID? = nil) -> Bool {
        condition.lock()
        guard key == nil || key == current else { condition.unlock(); return false }
        let old = waiter
        current = UUID()
        waiter = nil
        pending = nil
        expected = nil
        condition.signal()
        condition.unlock()
        old?.resume(throwing: CancellationError())
        return true
    }

    func read(_ format: Format, frame: UInt64, attempt key: UUID, failed: @escaping @Sendable () -> Void,
              decode: @escaping @Sendable (Sink) -> Bool) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { result in
            condition.lock()
            guard current == key, waiter == nil, expected == nil || expected == frame,
                  frame < format.frames else {
                condition.unlock()
                result.resume(throwing: CancellationError())
                return
            }
            waiter = result
            if expected == nil {
                expected = frame
                pending = { [self] in
                    let sink = Sink(self, key, format, frame)
                    guard sink.current else { return }
                    if !decode(sink) || !sink.finish() {
                        if invalidate(key) { failed() }
                    }
                }
                if !running {
                    running = true
                    queue.async { self.drain() }
                }
            }
            condition.signal()
            condition.unlock()
        }
    }

    private func take() -> (@Sendable () -> Void)? {
        condition.withLock {
            defer { pending = nil }
            if pending == nil { running = false }
            return pending
        }
    }

    private func drain() {
        while let job = take() { job() }
    }

    private func publish(_ chunk: [UInt8], through next: UInt64, attempt key: UUID) -> Bool {
        condition.lock()
        // The output holds up to four 100 ms buffers. Fail closed if the
        // consumer has disappeared without stopping its recording.
        let deadline = Date(timeIntervalSinceNow: 2)
        while current == key && waiter == nil {
            if !condition.wait(until: deadline) { break }
        }
        guard key == current, let result = waiter else { condition.unlock(); return false }
        expected = next
        waiter = nil
        condition.unlock()
        result.resume(returning: chunk)
        return true
    }

    /// Synchronous producer only. Copy from the borrowed decoder slice
    /// into at most one additional 100 ms block. Do not release the last
    /// block until the decoder validates end of input and total frames.
    final class Sink {
        private let owner: FlacBlocks
        private let key: UUID
        private let end: UInt64
        private let stride: Int
        private let capacity: Int
        private var cursor: UInt64
        private var chunk = [UInt8]()
        var current: Bool { owner.attempt == key }

        fileprivate init(_ owner: FlacBlocks, _ key: UUID, _ format: Format, _ first: UInt64) {
            self.owner = owner
            self.key = key
            self.end = format.frames
            self.stride = Int(format.channels) * Int(format.bits / 8)
            self.capacity = Int(format.rate / 10) * stride
            self.cursor = first
            chunk.reserveCapacity(capacity)
        }

        func write(frame: UInt64, bytes: UnsafePointer<UInt8>, count: UInt32) -> Bool {
            guard current, cursor == frame, count > 0, UInt64(count) <= end - cursor,
                  Int(count) * stride <= 16_384 else { return false }
            var offset = 0
            let length = Int(count) * stride
            while offset < length {
                let take = min(length - offset, capacity - chunk.count)
                chunk.append(contentsOf: UnsafeBufferPointer(start: bytes + offset, count: take))
                offset += take
                cursor += UInt64(take / stride)
                if chunk.count == capacity && cursor < end {
                    guard owner.publish(chunk, through: cursor, attempt: key) else { return false }
                    chunk = []
                    chunk.reserveCapacity(capacity)
                }
            }
            return current
        }

        fileprivate func finish() -> Bool {
            cursor == end && !chunk.isEmpty && owner.publish(chunk, through: cursor, attempt: key)
        }
    }
}
