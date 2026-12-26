import Foundation

/// One collector per outstanding request. Feed serialized chunks only. The
/// consumer validates the returned line with ListenerProbe before advancing.
struct ProbeFrames: Sendable {
    enum Event: Equatable, Sendable {
        case pending, line(Data), rejected, cancelled
    }

    private enum Phase { case collecting, delivered, rejected, cancelled }
    private var phase: Phase = .collecting
    private var buffer = Data(capacity: ListenerProbe.maxReplyBytes)

    var remainingBytes: Int {
        phase == .collecting ? ListenerProbe.maxReplyBytes - buffer.count : 0
    }

    mutating func cancel() {
        guard phase == .collecting else { return }
        phase = .cancelled
        buffer = Data()
    }

    /// EOF can accompany a complete line. The caller must not issue a
    /// follow-up request on a closed channel, even if the line is valid.
    mutating func receive(_ bytes: Data, eof: Bool = false) -> Event {
        if phase == .cancelled { return .cancelled }
        guard phase == .collecting, bytes.count <= remainingBytes,
              !bytes.contains(13) else { return reject() }

        // Scan only new bytes on partial reads. Reserve room for the LF.
        guard let lf = bytes.firstIndex(of: 10) else {
            guard !eof, bytes.count < remainingBytes else { return reject() }
            buffer.append(bytes)
            return .pending
        }

        // Never carry a second frame or partial suffix into a new request.
        guard lf == bytes.endIndex - 1 else { return reject() }
        buffer.append(bytes)
        guard buffer.contains(where: { $0 != 32 && $0 != 9 && $0 != 10 }) else { return reject() }
        phase = .delivered
        defer { buffer = Data() }
        return .line(buffer)
    }

    private mutating func reject() -> Event {
        phase = .rejected
        buffer = Data()
        return .rejected
    }
}
