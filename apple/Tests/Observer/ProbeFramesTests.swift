import Foundation

@main
enum ProbeFramesTests {
    static let limit = ListenerProbe.maxReplyBytes
    static let lf = Data([10])

    static func main() throws {
        let fixture = URL(fileURLWithPath: "fixtures/listener-v1.jsonl")
        let rows = try Data(contentsOf: fixture).split(separator: 10)
        precondition(rows.count == 50)
        func reply(_ index: Int) throws -> Data {
            let row = try JSONSerialization.jsonObject(with: rows[index - 1]) as! [String: Any]
            precondition(row["actor"] as? String == "C")
            return try JSONSerialization.data(withJSONObject: row["reply"]!, options: .sortedKeys) + lf
        }
        let capabilities = try reply(5)
        let session = try reply(30)
        var probe = ListenerProbe(library: "demo", session: 2)
        allSplits(capabilities)
        allSplits(session)
        probe.receive(bytewise(capabilities))
        precondition(probe.state == .awaitingSession)
        probe.receive(bytewise(session)) // legitimate repeated track IDs
        precondition(probe.state == .complete)

        let duplicate = String(decoding: capabilities, as: UTF8.self)
            .replacingOccurrences(of: "\"ok\":true", with: "\"ok\":true,\"ok\":true")
        var invalid = ListenerProbe(library: "demo", session: 2)
        invalid.receive(bytewise(Data(duplicate.utf8)))
        precondition(invalid.state == .rejected)

        for extra in [lf, capabilities, session, Data([123]), Data([32])] {
            rejected(capabilities + extra)
            rejected(capabilities.dropLast(), then: lf + extra)
        }
        rejected(lf)
        rejected(lf + session)
        rejected(Data([9, 32, 10]))
        rejected(Data([123, 13, 10]))
        rejected(Data([123]), then: Data([13, 10]))
        rejected(Data(), eof: true)
        rejected(capabilities.dropLast(), eof: true)

        let full = Data(repeating: 32, count: limit - capabilities.count) + capabilities
        precondition(bytewise(full) == full)
        rejected(Data([32]) + full)
        rejected(Data(repeating: 65, count: limit))
        rejected(Data(repeating: 65, count: limit - 1), then: Data([65]))
        rejected(full.prefix(limit - 2), then: Data([32]) + full.suffix(2))
        rejected(full.dropLast(), then: Data(), eof: true)

        var cancelled = ProbeFrames()
        cancelled.cancel()
        precondition(cancelled.remainingBytes == 0)
        precondition(cancelled.receive(session) == .cancelled)
        print("Passed \(capabilities.count + session.count + 2) splits with EOF and cancellation, bytewise framing up to \(limit) bytes, duplicates and aggregate limits.")
    }

    static func allSplits(_ data: Data) {
        // Exercise slices whose startIndex is nonzero.
        let bytes = (Data([0]) + data).dropFirst()
        for i in 0...bytes.count {
            let prefix = bytes.prefix(i)
            let suffix = bytes.dropFirst(i)
            var frames = ProbeFrames()
            if suffix.isEmpty {
                precondition(frames.receive(prefix, eof: true) == .line(data))
            } else {
                precondition(frames.receive(prefix) == .pending)
                precondition(frames.remainingBytes == limit - i)
                var cancelled = frames
                cancelled.cancel()
                cancelled.cancel()
                precondition(cancelled.remainingBytes == 0)
                precondition(cancelled.receive(suffix, eof: true) == .cancelled)
                var truncated = frames
                precondition(truncated.receive(Data(), eof: true) == .rejected)
                precondition(truncated.receive(suffix) == .rejected)
                precondition(frames.receive(suffix, eof: true) == .line(data))
            }
            precondition(frames.remainingBytes == 0)
            precondition(frames.receive(data) == .rejected)
            precondition(frames.remainingBytes == 0)
        }
    }

    static func bytewise(_ data: Data) -> Data {
        var frames = ProbeFrames()
        for (i, byte) in data.dropLast().enumerated() {
            precondition(frames.receive(Data([byte])) == .pending)
            precondition(frames.remainingBytes == limit - i - 1)
        }
        guard case .line(let line) = frames.receive(data.suffix(1)) else { preconditionFailure() }
        precondition(line == data && frames.remainingBytes == 0)
        return line
    }

    static func rejected(_ first: Data, then second: Data? = nil, eof: Bool = false) {
        var frames = ProbeFrames()
        if let second {
            precondition(frames.receive(first) == .pending)
            precondition(frames.receive(second, eof: eof) == .rejected)
        } else {
            precondition(frames.receive(first, eof: eof) == .rejected)
        }
        precondition(frames.remainingBytes == 0)
        precondition(frames.receive(Data([123, 125, 10])) == .rejected)
    }
}
