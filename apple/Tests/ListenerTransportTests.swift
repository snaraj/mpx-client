import Foundation

enum ListenerTransportTests {
    static func run() {
        let reference = Date(timeIntervalSince1970: 1000)
        let start = ContinuousClock.now
        func lifetime(_ issue: UInt64, _ expiry: UInt64) -> ListenerLifetime? {
            ListenerLifetime(issued: issue, expires: expiry, anchor: reference, start: start,
                             wall: reference.addingTimeInterval(9), now: start.advanced(by: .seconds(9)))
        }
        precondition(lifetime(1001, 1302) == nil && lifetime(1010, 1100) == nil && lifetime(1000, 1009) == nil)
        let grant = lifetime(1001, 1301)!
        let end = start.advanced(by: .seconds(301))
        let wall = reference.addingTimeInterval(299)
        precondition(grant.valid(end, wall: wall, now: end.advanced(by: .milliseconds(-1))))
        precondition(!grant.valid(end, wall: wall, now: end))
        precondition(!grant.valid(end, wall: reference.addingTimeInterval(301), now: start))
        precondition(!grant.valid(end, wall: reference, now: start))
        precondition(!grant.valid(start, wall: wall, now: start))

        var pending = ListeningDeadline(wall: reference, start: start)
        precondition(pending.admit(nil, at: wall, now: start.advanced(by: .seconds(299))))
        precondition(!pending.admit(nil, at: reference.addingTimeInterval(300), now: start))
        precondition(!pending.admit(nil, at: wall, now: start))
        var accepted = ListeningDeadline(wall: reference, start: start)
        precondition(accepted.admit(grant, at: wall, now: start.advanced(by: .seconds(299))))
        precondition(!accepted.admit(grant, at: reference.addingTimeInterval(301), now: start))
        precondition(!accepted.admit(grant, at: wall, now: start))
        var delayed = ListeningDeadline(wall: reference, start: start)
        precondition(!delayed.admit(grant, at: wall, now: end))
        precondition(!delayed.admit(grant, at: wall, now: start))

        let wallNow = Date()
        let epoch = UInt64(wallNow.timeIntervalSince1970)
        let live = ListenerLifetime(issued: epoch, expires: epoch + 100,
                                    anchor: wallNow, start: .now)!
        checkHandshakes(live)

        func admit(_ operation: ListenerRequest.Step, _ body: String, _ limit: Int) -> ListenerRequest? {
            ListenerRequest(Data((body + "\n").utf8), limit: limit, session: 2, step: operation)
        }
        let probe = #"{"op":"capabilities","protocol":1}"#
        let state = #"{"op":"state","session":2,"protocol":1}"#
        let query = #"{"op":"search","query":"","limit":32,"protocol":1}"#
        let detail = #"{"op":"detail","track":"11111111111111111111111111111111","protocol":1,"prepare":true}"#
        let audio = #"{"op":"read_binary","track":"11111111111111111111111111111111","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","offset":0,"count":256,"protocol":1}"#
        let bound = ListenerRequest.Step.ranges(String(repeating: "1", count: 32),
                                                String(repeating: "a", count: 64), 256)
        precondition(admit(bound, audio.replacingOccurrences(of: "aaaa", with: "bbbb"), 776) == nil)
        precondition(admit(bound, audio.replacingOccurrences(of: "1111", with: "2222"), 776) == nil)
        precondition(admit(bound, audio.replacingOccurrences(of: "\"offset\":0", with: "\"offset\":1"), 776) == nil)
        precondition(admit(.capabilities, probe, 65536)?.next == .state)
        precondition(admit(.state, state, 65536)?.next == .firstSearch)
        precondition(admit(.firstSearch, detail, 1048576) == nil)
        precondition(admit(.firstSearch, query, 1048576)?.next == .search)
        precondition(admit(.search, query, 1048576)?.seconds == 30)
        precondition(admit(.search, detail, 1048576)?.seconds == 125)
        precondition(admit(bound, audio, 776)?.payload == 256)
        rangeTiming(bound, Data((audio + "\n").utf8), admit(bound, audio, 776)!)
        precondition(admit(bound, audio, 775) == nil && admit(bound, detail, 1048576) == nil)
        precondition(admit(.search, audio, 776) == nil && admit(.state, probe, 65536) == nil)
        precondition(admit(.capabilities, state, 65536) == nil)
        precondition(admit(.capabilities, probe + "\n" + state, 65536) == nil)
        for invalid in [
            query.replacingOccurrences(of: "32", with: "33"),
            query.replacingOccurrences(of: "32", with: "true"),
            query.replacingOccurrences(of: "search", with: "play"),
            query.replacingOccurrences(of: "32", with: "32,\"client\":1"),
            query.replacingOccurrences(of: "32", with: "32,\"after\":0"),
            query.replacingOccurrences(of: "32", with: "32,\"limit\":32"),
            detail.replacingOccurrences(of: "true", with: "1")
        ] { precondition(admit(.search, invalid, 1048576) == nil) }
        let base = #"{"ok":true,"result":{"audio":"MPX1","protocol":1,"library":"demo","session":2,"controller":null,"scopes":"#
        for (scopes, accepted) in [
            (#"["session.observe","catalog.read","audio.read"]"#, true),
            (#"["catalog.read","audio.read","session.observe","art.read","playlist.read"]"#, false),
            (#"["session.observe","audio.read","audio.read"]"#, false),
            (#"["session.observe","catalog.read","session.control"]"#, false)
        ] {
            var parser = ListenerProbe(library: "demo", session: 2, profile: .listening)
            parser.receive(Data((base + scopes + "}}\n").utf8))
            precondition(parser.state == (accepted ? .awaitingSession : .rejected))
        }
        print("PASS exact listening scopes, command order, shape, limits and exclusive deadlines")
    }

    private static func rangeTiming(_ step: ListenerRequest.Step, _ message: Data, _ operation: ListenerRequest) {
        let now = ContinuousClock.now
        let frame = Data(repeating: 10, count: 264)
        let success = #""ok":true,"result":{}}"# + "\n"
        let original = frame + Data(("{"+success).utf8)
        func reply(_ number: String) -> Data {
            frame + Data((#"{"diagnostics_v1":{"server_us":\#(number)},"# + success).utf8)
        }
        let ended = RangePermission(end: now)
        precondition(!ended.claim(at: now))
        let cancelled = RangePermission(end: now + .seconds(5))
        cancelled.revoke()
        var inactive = ListenerRangeTiming()
        inactive.arm(cancelled)
        precondition(inactive.sending(message, operation, at: now) == message)
        let permission = RangePermission(end: now + .seconds(5))
        var timing = ListenerRangeTiming()
        timing.arm(permission)
        let outgoing = timing.sending(message, operation, at: now)
        precondition(outgoing.starts(with: #"{"diagnostics_v1":true,"#.utf8))
        precondition(ListenerRequest(outgoing, limit: 776, session: 2, step: step) == nil)
        precondition(timing.sending(message, operation, at: now) == message && !permission.claim(at: now))
        timing.receiveReady(at: now + .microseconds(40_010), entered: now + .microseconds(40_002))
        timing.receiveReady(at: now + .microseconds(40_030), entered: now + .microseconds(40_025))
        timing.received(at: now + .microseconds(40_050))
        timing.received(at: now + .seconds(2))
        var valid = reply("40000")
        timing.normalize(&valid, payload: 256, at: now + .microseconds(60_050))
        precondition(valid == original)
        let sampled = timing.sample(accepted: true)!
        precondition(sampled.milliseconds == 40 && sampled.split!.wait == 40_050 && sampled.split!.server == 40_000)
        precondition(timing.sample(accepted: false)!.split == nil)
        precondition(sampled.split!.fields.contains(#""client_us":40"#))
        precondition(sampled.split!.fields.contains(#""residual_us":10"#))
        precondition(sampled.split!.fields.contains(#""handoff_us":8"#))
        precondition(sampled.split!.fields.contains(#""frame_tail_us":20000"#))
        let conflict = RangeSplit(wait: 120, arrival: 110, server: 100, callback: 90)
        precondition(!conflict.paired && !conflict.fields.contains("residual_us"))
        for bad in ["00", "-3", "+3", " 3", "3.1", "1e3", "30000001", "9999999999", "true", #"1,"x":2"#] {
            var bytes = reply(bad)
            timing.normalize(&bytes, payload: 256)
            precondition(bytes == reply(bad))
        }
        var extra = reply("55")
        extra.append(0)
        timing.normalize(&extra, payload: 256)
        precondition(extra != original) // never erase surplus bytes
        for allowed in [false, true] {
            var clock = ListenerRangeTiming()
            clock.arm(allowed ? RangePermission(end: now + .seconds(1)) : nil)
            let request = clock.sending(message, operation, at: now)
            precondition((request != message) == allowed)
            clock.receiveReady(at: now + .microseconds(18))
            clock.received(at: now + .microseconds(20))
            var unmodified = original
            clock.normalize(&unmodified, payload: 256)
            precondition(unmodified == original)
            let split = clock.sample(accepted: true)!.split
            precondition(allowed ? split!.fields.contains("absent") : split == nil)
            var timed = reply("30000000")
            clock.normalize(&timed, payload: 256)
            precondition((timed == original) == allowed)
            if allowed {
                let fields = clock.sample(accepted: true)!.split!.fields
                precondition(fields.contains("inconsistent") && !fields.contains("residual_us"))
            }
        }
        print("PASS single authorized timing, ordinary and malformed replies, paired and inconsistent waits")
    }

    private struct Evidence: ListeningChallenge {
        let peer: Int?
        let parameters: Int?

        func samePeer(as other: Self) -> Bool { peer != nil && peer == other.peer }
        func sameParameters(as other: Self) -> Bool { parameters != nil && parameters == other.parameters }
    }

    private static func checkHandshakes(_ live: ListenerLifetime) {
        typealias Gate = ListeningHandshake<Evidence>
        enum Reply { case identity, empty, refused }
        let first = Evidence(peer: 1, parameters: 2)
        let matching = Evidence(peer: 1, parameters: 2)
        let changedPeer = Evidence(peer: 3, parameters: 2)
        let missingPeer = Evidence(peer: nil, parameters: 2)

        // An accepted repeat and a terminal refusal both complete with no identity.
        // Check the return value separately and require exactly one completion.
        func expect(_ gate: Gate, _ evidence: Evidence, _ reply: Reply, current: () -> Bool = { true }) {
            var supplied = [Bool]()
            let accepted = gate.respond(evidence, current: current) { supplied.append($0) }
            precondition(accepted == (reply != .refused) && supplied == [reply == .identity])
        }
        func started() -> Gate {
            let gate = Gate(live)
            gate.begin(until: live.end)
            return gate
        }
        func verified(responses: Int = 0) -> Gate {
            let gate = started()
            precondition(gate.verify(true))
            if responses >= 1 { expect(gate, first, .identity) }
            if responses == 2 { expect(gate, matching, .empty) }
            return gate
        }
        func terminal(_ gate: Gate) {
            precondition(!gate.finish { matching })
            expect(gate, first, .refused)
            gate.begin(until: live.end)
            precondition(!gate.verify(true))
        }

        for count in 1...2 {
            let ready = verified(responses: count)
            precondition(ready.finish { matching })
            terminal(ready)

            let canceled = verified(responses: count)
            canceled.close()
            terminal(canceled)

            let late = verified(responses: count)
            precondition(!late.verify(true))
            terminal(late)

            for evidence in [nil, missingPeer, changedPeer] {
                let gate = verified(responses: count)
                precondition(!gate.finish { evidence })
                terminal(gate)
            }
            let closing = verified(responses: count)
            precondition(!closing.finish {
                closing.close()
                return matching
            })
            terminal(closing)
        }

        for evidence in [changedPeer, missingPeer, Evidence(peer: 1, parameters: nil),
                         Evidence(peer: 1, parameters: 3), Evidence(peer: nil, parameters: nil)] {
            let gate = verified(responses: 1)
            expect(gate, evidence, .refused)
            terminal(gate)
        }
        let third = verified(responses: 2)
        expect(third, matching, .refused)
        terminal(third)

        // Losing eligibility on either side of a comparison must prevent release.
        // Reentrant callbacks must invalidate the operation already in progress.
        for prior in 0...1 {
            for failure in 1...2 {
                let gate = verified(responses: prior)
                var calls = 0
                expect(gate, matching, .refused) {
                    calls += 1
                    return calls != failure
                }
                precondition(calls == failure)
                terminal(gate)
            }
            let canceled = verified(responses: prior)
            var calls = 0
            expect(canceled, matching, .refused) {
                calls += 1
                if calls == 2 { canceled.close() }
                return true
            }
            precondition(calls == 2)
            terminal(canceled)

            let early = verified(responses: prior)
            expect(early, matching, .refused) {
                precondition(!early.finish { first })
                return true
            }
            terminal(early)

            // The outer completion already got its answer. A nested challenge
            // gets no identity and neither call can advance the handshake.
            let nested = verified(responses: prior)
            var answers = [Bool]()
            let advanced = nested.respond(matching, current: { true }) { supplied in
                answers.append(supplied)
                expect(nested, matching, .refused)
            }
            precondition(!advanced && answers == [prior == 0])
            terminal(nested)
        }

        let expired = Gate(live)
        expired.begin(until: .now)
        precondition(!expired.verify(true))
        terminal(expired)
        let earlyVerify = Gate(live)
        precondition(!earlyVerify.verify(true))
        earlyVerify.begin(until: live.end)
        precondition(!earlyVerify.verify(true))
        let restarted = started()
        restarted.begin(until: live.end)
        precondition(!restarted.verify(true))
        let untrusted = started()
        precondition(!untrusted.verify(false) && !untrusted.verify(true))
        let duplicate = verified()
        precondition(!duplicate.verify(true))
        expect(duplicate, first, .refused)
        let beforeVerification = started()
        expect(beforeVerification, first, .refused)
        precondition(!beforeVerification.verify(true))
        let beforeChallenge = verified()
        precondition(!beforeChallenge.finish { matching })
        expect(beforeChallenge, first, .refused)
        let beforeTrust = started()
        beforeTrust.close()
        precondition(!beforeTrust.verify(true))
        let beforeRelease = verified()
        beforeRelease.close()
        expect(beforeRelease, first, .refused)
    }
}
