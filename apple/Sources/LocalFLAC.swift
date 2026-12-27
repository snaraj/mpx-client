import Foundation

// One explicit file selection, independent of the library and any listening
// grant. A bounded snapshot avoids retaining access to the original, mapping
// a changing file, or converting a whole track to PCM before the first play.
final class LocalFLAC: Sendable {
    static let maxBytes = 32 * 1024 * 1024
    private let data: [UInt8]
    private let layout: mpx_flac_layout
    private let blocks = FlacBlocks()
    let format: Format

    static func open(_ url: URL) async throws -> LocalFLAC {
        guard mpx_stream_flac_available() else { throw LocalError.format }
        let job = Task.detached(priority: .userInitiated) { try LocalFLAC(url) }
        return try await withTaskCancellationHandler {
            let item = try await job.value
            try Task.checkCancellation()
            return item
        } onCancel: { job.cancel() }
    }

    private init(_ url: URL) throws {
        try Task.checkCancellation()
        guard url.isFileURL, !url.path.contains("\0"), url.pathExtension.lowercased() == "flac",
              url.host().map({ $0.isEmpty || $0 == "localhost" }) ?? true else { throw LocalError.file }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LocalError.file }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw LocalError.file }
        guard info.st_size > 0, info.st_size <= Self.maxBytes else { throw LocalError.size }
        let bytes = try [UInt8](unsafeUninitializedCapacity: Int(info.st_size)) { buffer, initialized in
            guard let start = buffer.baseAddress else { throw LocalError.file }
            while initialized < buffer.count {
                try Task.checkCancellation()
                let n = Darwin.read(fd, start + initialized, min(65536, buffer.count - initialized))
                if n == -1 && errno == EINTR { continue }
                guard n > 0 else { throw LocalError.file }
                initialized += n
            }
        }
        var end = stat()
        guard fstat(fd, &end) == 0, info.st_size == end.st_size,
              info.st_mtimespec.tv_sec == end.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == end.st_mtimespec.tv_nsec,
              info.st_ctimespec.tv_sec == end.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == end.st_ctimespec.tv_nsec else { throw LocalError.file }
        try Task.checkCancellation()
        var layout = mpx_flac_layout()
        guard mpx_preview_flac_probe(bytes, UInt32(bytes.count), &layout) else { throw LocalError.format }
        self.data = bytes
        self.layout = layout
        format = try Format(flac: layout)
    }

    var attempt: UUID { blocks.attempt }
    func cancelPending() { blocks.invalidate() }

    private static let live: mpx_flac_live = { context in
        guard let context else { return false }
        return Unmanaged<FlacBlocks.Sink>.fromOpaque(context).takeUnretainedValue().current
    }
    private static let consume: mpx_flac_consume = { context, frame, bytes, count in
        guard let context, let bytes else { return false }
        let sink = Unmanaged<FlacBlocks.Sink>.fromOpaque(context).takeUnretainedValue()
        return sink.current && sink.write(frame: frame, bytes: bytes, count: count) && sink.current
    }

    func read(frame: UInt64, attempt key: UUID) async throws -> [UInt8] {
        let result = try await blocks.read(format, frame: frame, attempt: key, failed: {}) {
            [data, layout] sink in
            var layout = layout
            return withExtendedLifetime(sink) {
                mpx_preview_flac_decode(data, UInt32(data.count), &layout, frame,
                                        Unmanaged.passUnretained(sink).toOpaque(), Self.live, Self.consume)
            }
        }
        guard key == attempt else { throw CancellationError() }
        return result
    }
}

@MainActor
protocol PreviewOutput: AnyObject {
    var position: Double? { get }
    func stop(discardGraph: Bool)
    func play(preview: LocalFLAC, seconds: Double, notify: @escaping (Output.Event) -> Void)
}
