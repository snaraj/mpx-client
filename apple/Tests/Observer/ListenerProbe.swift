import Foundation

/// Single-use, read-only observer probe for the demo grant. The caller frames
/// each reply on the same authenticated channel and bounds it before buffering.
struct ListenerProbe: Sendable {
    enum State: Equatable, Sendable { case awaitingCapabilities, awaitingSession, complete, rejected }
    private(set) var state: State = .awaitingCapabilities

    // Both demo replies must fit this tighter local limit, including LF.
    static let maxReplyBytes = 65_536

    var request: Data? {
        switch state {
        case .awaitingCapabilities: Data("{\"op\":\"capabilities\",\"protocol\":1}\n".utf8)
        case .awaitingSession: Data("{\"op\":\"state\",\"protocol\":1,\"session\":2}\n".utf8)
        case .complete, .rejected: nil
        }
    }

    mutating func receive(_ line: Data) {
        guard (2...Self.maxReplyBytes).contains(line.count), line.last == 10,
              let fields = Self.fieldCount(line.dropLast()) else {
            state = .rejected
            return
        }
        switch state {
        case .awaitingCapabilities:
            let caps = try? JSONDecoder().decode(Reply<Capabilities>.self, from: line)
            state = fields == 8 && caps?.ok == true && caps?.result.valid == true
                ? .awaitingSession : .rejected
        case .awaitingSession:
            let snapshot = try? JSONDecoder().decode(Reply<Session>.self, from: line)
            state = snapshot?.ok == true && snapshot?.result.valid(fields: fields) == true
                ? .complete : .rejected
        case .complete, .rejected:
            state = .rejected
        }
    }

    // Foundation can collapse duplicate keys, tolerate trailing commas and
    // coerce 1.0 into an integer. Check those tokens separately. The schemas
    // require every counted field, even nullable ones, in any key order.
    private static func fieldCount(_ body: Data) -> Int? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        var count = 0, quoted = false, escaped = false
        var last: Unicode.Scalar = " "
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\0" { return nil }
            if escaped { escaped = false; continue }
            if quoted && scalar == "\\" { escaped = true; continue }
            if scalar == "\"" { quoted.toggle(); last = scalar; continue }
            if quoted { continue }
            switch scalar {
            case "\t", " ": continue
            case ":": count += 1
            case "]", "}": if last == "," { return nil }
            case ".", "-", "+", "E": return nil
            case "e" where ("0"..."9").contains(last): return nil
            default: break
            }
            last = scalar
        }
        return count
    }

    private struct Reply<T: Decodable>: Decodable {
        let ok: Bool
        let result: T
    }

    private struct Reference: Decodable {
        let value: String?
        init(from decoder: Swift.Decoder) throws {
            let field = try decoder.singleValueContainer()
            value = field.decodeNil() ? nil : try field.decode(String.self)
        }
    }

    private struct Capabilities: Decodable {
        let audio, library: String
        let controller: Reference
        let `protocol`, session: UInt8
        let scopes: [String]

        var valid: Bool {
            `protocol` == 1 && audio == "MPX1" && library == "demo" && session == 2 &&
            controller.value == nil && scopes.count == 5 &&
            Set(scopes) == ["catalog.read", "art.read", "audio.read", "session.observe", "playlist.read"]
        }
    }

    private struct Session: Decodable {
        let session: UInt8
        let session_rev: String
        let rev, occurrence: UInt64
        let owner, track: Reference
        let playing: Bool
        let queue: [String]
        let playlist: Bool?
        let position_ms: UInt32?
        let position_seq, seek_rev: UInt64?

        static func identifier(_ id: String) -> Bool {
            id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        func valid(fields: Int) -> Bool {
            // session_rev is opaque. Repeated tracks in the queue are valid.
            guard session == 2, (1...53).contains(session_rev.utf8.count),
                  session_rev.utf8.allSatisfy({ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._".utf8.contains($0) }),
                  queue.count <= 500, queue.allSatisfy(Self.identifier),
                  rev > 0 || queue.isEmpty, occurrence <= rev,
                  owner.value.map(Self.identifier) != false, !playing || owner.value != nil else { return false }

            var expected = 10 // envelope, then eight required state fields
            if playlist != nil { expected += 1 }
            switch (position_ms, position_seq, seek_rev) {
            case (nil, nil, nil): break
            case (.some, let seq?, let seek?):
                guard (1..<(1 << 53)).contains(seq), seek <= rev else { return false }
                expected += 3
            default: return false
            }
            guard fields == expected else { return false }
            if let id = track.value { return Self.identifier(id) && occurrence > 0 }
            return occurrence == 0 && owner.value == nil && playlist == nil && position_seq == nil
        }
    }
}
