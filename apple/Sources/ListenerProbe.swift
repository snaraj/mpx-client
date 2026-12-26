import Foundation

/// Single-use probe for one confirmed observer grant. The caller frames
/// each reply on the same authenticated channel and bounds it before buffering.
struct ListenerProbe: Sendable {
    enum State: Equatable, Sendable { case awaitingCapabilities, awaitingSession, complete, rejected }
    private(set) var state: State = .awaitingCapabilities

    enum Profile: Sendable {
        case observer, listening
        var scopes: Set<String> {
            switch self {
            case .observer: ["catalog.read", "art.read", "audio.read", "session.observe", "playlist.read"]
            case .listening: ["catalog.read", "audio.read", "session.observe"]
            }
        }
    }
    private let profile: Profile
    private let library: String
    private let session: UInt8

    init(library: String, session: UInt8, profile: Profile = .observer) {
        self.profile = profile
        self.library = library
        self.session = session
        guard (1...8).contains(session), (1...64).contains(library.utf8.count),
              library.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 }) else {
            state = .rejected
            return
        }
    }

    // Both probe replies must fit this tighter local limit, including LF.
    static let maxReplyBytes = 65_536

    var request: Data? {
        switch state {
        case .awaitingCapabilities: Data("{\"op\":\"capabilities\",\"protocol\":1}\n".utf8)
        case .awaitingSession: Data("{\"op\":\"state\",\"protocol\":1,\"session\":\(session)}\n".utf8)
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
            state = fields == 8 && caps?.ok == true && caps?.result.valid(library: library, session: session, profile: profile) == true
                ? .awaitingSession : .rejected
        case .awaitingSession:
            let snapshot = try? JSONDecoder().decode(Reply<Session>.self, from: line)
            state = snapshot?.ok == true && snapshot?.result.valid(fields: fields, session: session, profile: profile) == true
                ? .complete : .rejected
        case .complete, .rejected:
            state = .rejected
        }
    }

    // Foundation can collapse duplicate keys, tolerate trailing commas and
    // coerce 1.0 into an integer. Check those tokens separately. The schemas
    // require every counted field, even nullable ones, in any key order.
    static func fieldCount(_ body: Data, integersOnly: Bool = true) -> Int? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        var depth = 0, count = 0, quoted = false, escaped = false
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
            case "[", "{":
                depth += 1
                guard depth <= 8 else { return nil }
            case "]", "}":
                guard depth > 0, last != "," else { return nil }
                depth -= 1
            case ".", "-", "+", "E": if integersOnly { return nil }
            case "e" where integersOnly && ("0"..."9").contains(last): return nil
            default: break
            }
            last = scalar
        }
        return depth == 0 && !quoted ? count : nil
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

        func valid(library expectedLibrary: String, session expectedSession: UInt8, profile: Profile) -> Bool {
            `protocol` == 1 && audio == "MPX1" && library.utf8.elementsEqual(expectedLibrary.utf8) && session == expectedSession &&
            controller.value == nil && scopes.count == profile.scopes.count && Set(scopes) == profile.scopes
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

        func valid(fields: Int, session expectedSession: UInt8, profile: Profile) -> Bool {
            // The private listening grant has no room or controller. Its
            // snapshot carries only the fresh generation and empty state.
            if profile == .listening {
                return fields == 10 && session == expectedSession && rev == 0 && occurrence == 0 &&
                    owner.value == nil && track.value == nil && !playing && queue.isEmpty &&
                    session_rev.hasSuffix(".0") && Self.identifier(String(session_rev.dropLast(2)))
            }
            // session_rev is opaque. Repeated tracks in the queue are valid.
            guard session == expectedSession, (1...53).contains(session_rev.utf8.count),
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
