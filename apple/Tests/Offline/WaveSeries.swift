import CryptoKit
import Foundation

/// Isolated bench only. The caller supplies the trusted fixture description
/// and delivers one complete MPX1 frame from each fresh request, in order.
struct WaveSeries: Sendable {
    enum State: Sendable { case awaitingFrame, complete, rejected }

    final class Request: Sendable {
        let wire: Data
        let frameBytes: Int
        fileprivate let header: Data
        fileprivate let trailer: Data

        fileprivate init(track: String, sha256: String, total: Int, offset: Int, count: Int) {
            wire = Data("""
            {"count":\(count),"offset":\(offset),"op":"read_binary","protocol":1,"sha256":"\(sha256)","track":"\(track)"}\n
            """.utf8)
            header = Data([0, 77, 80, 88]) + withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }
            trailer = Data("""
            {"ok":true,"result":{"mime":"audio/wav","offset":\(offset),"sha256":"\(sha256)","size":\(total),"track":"\(track)"}}\n
            """.utf8)
            frameBytes = header.count + count + trailer.count
        }
    }

    private let track, sha256: String
    private let total, chunk: Int
    private var buffer: Data
    private(set) var request: Request?
    private(set) var state: State = .awaitingFrame
    var data: Data? { state == .complete ? buffer : nil }

    init?(track: String, sha256: String, total: Int, chunk: Int = 262_144) {
        func hex(_ s: String, length: Int) -> Bool {
            s.utf8.count == length && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard hex(track, length: 32), hex(sha256, length: 64),
              (48...4_194_304).contains(total), total.isMultiple(of: 4),
              (1...1_048_576).contains(chunk) else { return nil }
        self.track = track
        self.sha256 = sha256
        self.total = total
        self.chunk = chunk
        buffer = Data(capacity: total)
        request = nextRequest()
    }

    private func nextRequest() -> Request {
        Request(track: track, sha256: sha256, total: total, offset: buffer.count,
                count: min(chunk, total - buffer.count))
    }

    mutating func receive(_ frame: Data, for origin: Request) {
        guard state == .awaitingFrame, request === origin, frame.count == origin.frameBytes,
              frame.starts(with: origin.header), frame.suffix(origin.trailer.count) == origin.trailer else {
            return cancel()
        }
        buffer.append(frame.dropFirst(origin.header.count).dropLast(origin.trailer.count))
        if buffer.count < total {
            request = nextRequest()
            return
        }
        let digest = SHA256.hash(data: buffer).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256, isSilentFixture() else { return cancel() }
        request = nil
        state = .complete
    }

    mutating func cancel() {
        request = nil
        buffer = Data()
        state = .rejected
    }

    // The fixture is canonical 44.1 kHz, signed PCM16 stereo, with no metadata.
    private func isSilentFixture() -> Bool {
        func little(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) } }
        var header = Data("RIFF".utf8) + little(total - 8) + Data("WAVEfmt ".utf8)
        header += little(16) + Data([1, 0, 2, 0]) + little(44_100) + little(176_400)
        header += Data([4, 0, 16, 0]) + Data("data".utf8) + little(total - 44)
        return buffer.starts(with: header) && buffer.dropFirst(header.count).allSatisfy { $0 == 0 }
    }
}
