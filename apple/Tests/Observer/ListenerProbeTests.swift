import Foundation

@main
enum ListenerProbeTests {
    static func main() throws {
        let fixture = URL(fileURLWithPath: "fixtures/listener-v1.jsonl")
        let rows = try Data(contentsOf: fixture).split(separator: 10).map {
            try JSONSerialization.jsonObject(with: $0) as! [String: Any]
        }
        precondition(rows.count == 50)
        func line(_ number: Int, _ field: String = "reply") throws -> Data {
            try JSONSerialization.data(withJSONObject: rows[number - 1][field]!,
                                       options: [.sortedKeys, .withoutEscapingSlashes]) + Data([10])
        }
        let capabilities = try line(5)
        let snapshot = try line(30)
        let empty = try line(6)
        let firstRequest = try line(5, "request")
        let secondRequest = try line(30, "request")
        let start = ListenerProbe(library: "demo", session: 2)
        precondition(start.state == .awaitingCapabilities && start.request == firstRequest)
        var bound = start
        bound.receive(capabilities)
        precondition(bound.state == .awaitingSession && bound.request == secondRequest)

        // Only compare inbound shapes. No fixture request is sent or executed.
        let snapshots = [6, 9, 10, 11, 12, 13, 14, 17, 27, 29, 30, 34, 46]
        for n in 1...rows.count {
            let reply = try line(n)
            var first = start
            first.receive(reply)
            precondition(first.state == (n == 5 ? .awaitingSession : .rejected))
            precondition(first.request == (n == 5 ? secondRequest : nil))
            var second = bound
            second.receive(reply)
            precondition(second.state == (snapshots.contains(n) ? .complete : .rejected))
            precondition(second.request == nil)
            second.receive(capabilities)
            precondition(second.state == .rejected && second.request == nil)
        }

        var unordered = start
        unordered.receive(Data("""
        {"result": { "session": 2, "protocol": 1, "controller": null, "library": "demo", "scopes": ["session.observe","art.read","catalog.read","audio.read","playlist.read"], "audio":"MPX1"}, "ok": true}\n
        """.utf8))
        precondition(unordered.state == .awaitingSession)
        unordered.receive(Data("""
        \t{ "result": {"session": 2, "rev": 0, "session_rev": "opaque-id_2.1", "queue": [], "track": null, "owner": null, "occurrence": 0, "playing": false}, "ok": true } \n
        """.utf8))
        precondition(unordered.state == .complete && unordered.request == nil)

        let padded = Data(repeating: 32, count: ListenerProbe.maxReplyBytes - capabilities.count) + capabilities
        var atLimit = start
        atLimit.receive(padded)
        precondition(atLimit.state == .awaitingSession)
        func reject(_ probe: ListenerProbe, _ data: Data, at source: UInt = #line) {
            var copy = probe
            copy.receive(data)
            precondition(copy.state == .rejected && copy.request == nil, "case at \(source)")
        }
        reject(start, Data([32]) + padded)
        reject(start, Data())
        reject(start, Data([10]))
        reject(start, capabilities.dropLast())
        reject(start, capabilities + Data([10]))
        reject(start, Data([255]) + capabilities)
        reject(start, capabilities + snapshot)
        reject(start, capabilities.dropLast() + Data([13, 10]))
        reject(start, capabilities.dropLast() + Data([0, 10]))
        let text = String(decoding: capabilities.dropLast(), as: UTF8.self)
        reject(start, text.data(using: .utf16LittleEndian)! + Data([10]))
        reject(start, text.data(using: .utf16BigEndian)! + Data([10]))
        reject(bound, snapshot.dropLast(3) + Data([10]))

        func mutate(_ probe: ListenerProbe, _ base: Data, _ find: String, _ replace: String, at source: UInt = #line) {
            let changed = String(decoding: base, as: UTF8.self).replacingOccurrences(of: find, with: replace)
            let bytes = Data(changed.utf8)
            precondition(bytes != base)
            reject(probe, bytes, at: source)
        }
        mutate(start, capabilities, "demo", "other")
        mutate(start, capabilities, "MPX1", "MPX2")
        mutate(start, capabilities, "catalog.read", "art.read")
        mutate(start, capabilities, "art.read", "other")
        mutate(start, capabilities, "art.read", "session.control")
        mutate(start, capabilities, "null", "\"00000000000000000000000000000001\"")
        mutate(start, capabilities, "\"controller\":null,", "\"unknown\":null,")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":2")
        mutate(start, capabilities, "\"session\":2", "\"session\":1")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":true")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":1.0")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":1e0")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":01")
        mutate(start, capabilities, "\"protocol\":1", "\"protocol\":\"1\"")
        mutate(start, capabilities, "true", "false")
        mutate(start, capabilities, "true", "1")
        mutate(start, capabilities, "\"ok\":true", "\"ok\":true,\"ok\":true")
        mutate(start, capabilities, "\"ok\":true", "\"ok\":true,\"o\\u006b\":true")
        mutate(start, capabilities, "\"ok\":true", "\"ok\":true,\"extra\":\"x:y\"")
        mutate(start, capabilities, "}}", ",\t}}")
        mutate(start, capabilities, "]", ", ]")
        mutate(start, capabilities, "true,", "true,\n")
        mutate(bound, snapshot, "\"session\":2", "\"session\":3")
        mutate(bound, snapshot, "\"session\":2", "\"session\":2,\"session\":2")
        mutate(bound, snapshot, "\"rev\":6", "\"rev\":-1")
        mutate(bound, snapshot, "\"rev\":6", "\"rev\":6.0")
        mutate(bound, snapshot, "\"rev\":6", "\"rev\":6E0")
        mutate(bound, snapshot, "\"occurrence\":2", "\"occurrence\":0")
        mutate(bound, snapshot, "\"occurrence\":2", "\"occurrence\":7")
        mutate(bound, snapshot, "\"position_ms\":500", "\"position_ms\":4294967296")
        mutate(bound, snapshot, "\"position_ms\":500,", "")
        mutate(bound, snapshot, "\"position_seq\":2", "\"position_seq\":9007199254740992")
        mutate(bound, snapshot, "\"position_seq\":2", "\"position_seq\":0")
        mutate(bound, snapshot, "\"seek_rev\":5", "\"seek_rev\":7")
        mutate(bound, snapshot, "\"seek_rev\":5", "\"seek_rev\":null")
        mutate(bound, snapshot, "\"playlist\":true", "\"playlist\":null")
        mutate(bound, snapshot, "false", "0")
        mutate(bound, snapshot, "\"queue\":[", "\"queue\":[\"invalid\",")
        mutate(bound, snapshot, "\"queue\":[", "\"queue\":[" + String(repeating: "\"00000000000000000000000000000004\",", count: 499))
        mutate(bound, snapshot, "00000000000000000000000000000002", "bad")
        mutate(bound, snapshot, "00000000000000000000000000000003.6", "")
        mutate(bound, empty, "\"owner\":null,", "\"other\":null,")
        mutate(bound, empty, "\"track\":null", "\"track\":\"00000000000000000000000000000004\"")
        mutate(bound, empty, "false", "true")
        mutate(bound, empty, "\"occurrence\":0", "\"occurrence\":1")
        mutate(bound, try line(9), "\"00000000000000000000000000000001\"", "null")
        print("Passed 50 fixture rows in both phases, framing, role, state and ordering checks.")
    }
}
