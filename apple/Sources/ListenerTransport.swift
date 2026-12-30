import Foundation
import Network
import Security
import os

// Capture both clocks before the approval request. A delayed response or a
// backward clock change cannot restart a grant. Neither clock can extend it.
struct ListenerLifetime: Sendable {
    let issued: TimeInterval
    let expires: TimeInterval
    let end: ContinuousClock.Instant

    init?(issued: UInt64, expires: UInt64, anchor: Date, start: ContinuousClock.Instant,
          wall: Date = Date(), now: ContinuousClock.Instant = .now) {
        guard issued < expires, expires - issued <= 300, now >= start,
              wall >= anchor, wall.timeIntervalSince1970 >= Double(issued),
              wall.timeIntervalSince1970 < Double(expires) else { return nil }
        let time = Double(expires) - anchor.timeIntervalSince1970
        guard time > 0, time <= 600 else { return nil }
        end = min(start.advanced(by: .seconds(time)), now.advanced(by: .seconds(Double(expires) - wall.timeIntervalSince1970)))
        guard now < end else { return nil }
        self.issued = Double(issued)
        self.expires = Double(expires)
    }

    func valid(_ deadline: ContinuousClock.Instant, wall: Date = Date(),
               now: ContinuousClock.Instant = .now) -> Bool {
        now < min(deadline, end) && wall.timeIntervalSince1970 >= issued && wall.timeIntervalSince1970 < expires
    }
}

// The listener has no general request API. Reject new operations, scope
// selectors and surplus fields here even if a future caller constructs them.
struct ListenerRequest {
    enum Step: Equatable {
        case capabilities, state, firstSearch, search
        case preparing(String)
        case ranges(String, String, UInt64)
    }
    let next: Step
    let seconds: Int
    let payload: UInt32

    init?(_ message: Data, limit: Int, session: UInt8, step: Step) {
        guard (2...65536).contains(message.count), message.last == 10,
              let fields = ListenerProbe.fieldCount(message.dropLast()),
              let row = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              row.count == fields, let op = row["op"] as? String else { return nil }
        func number(_ key: String) -> UInt64? {
            guard let n = row[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return UInt64(n.stringValue)
        }
        func hex(_ key: String, _ length: Int) -> Bool {
            guard let value = row[key] as? String, value.utf8.count == length else { return false }
            return value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard number("protocol") == 1 else { return nil }
        var count: UInt32 = 0
        switch (step, op) {
        case (.capabilities, "capabilities") where fields == 2 && limit == 65536:
            next = .state
            seconds = 10
        case (.state, "state") where fields == 3 && limit == 65536 && number("session") == UInt64(session):
            next = .firstSearch
            seconds = 10
        case (.firstSearch, "search"), (.search, "search"):
            guard limit == 1048576, number("limit") == 32,
                  let query = row["query"] as? String, ListenerCatalog.accepts(query),
                  fields == 4 || (step == .search && fields == 5 && (number("after") ?? 0) > 0) else { return nil }
            next = .search
            seconds = 30
        case (.search, "detail"):
            guard limit == 1048576, fields == 4, hex("track", 32),
                  let flag = row["prepare"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return nil }
            guard let selected = row["track"] as? String else { return nil }
            next = .preparing(selected)
            seconds = 125
        case let (.ranges(track, sha, bytes), "read_binary"):
            guard fields == 6, hex("track", 32), hex("sha256", 64),
                  row["track"] as? String == track, row["sha256"] as? String == sha,
                  let offset = number("offset"), offset < bytes,
                  let size = number("count"), (1...131072).contains(size), size <= bytes - offset,
                  limit == Int(size) + 520 else { return nil }
            next = step
            seconds = 30
            count = UInt32(size)
        default: return nil
        }
        payload = count
    }
}

// One gate per connection. The first verified challenge may supply an
// identity. A matching repeat can only be answered with no identity.
protocol ListeningChallenge: Sendable {
    func samePeer(as other: Self) -> Bool
    func sameParameters(as other: Self) -> Bool
}

private struct TLSChallenge: ListeningChallenge, @unchecked Sendable {
    // The trust queue owns the callback. The ready event can compare the
    // retained metadata only after the final callback has returned.
    let metadata: sec_protocol_metadata_t

    func samePeer(as other: Self) -> Bool {
        sec_protocol_metadata_peers_are_equal(metadata, other.metadata)
    }

    func sameParameters(as other: Self) -> Bool {
        sec_protocol_metadata_challenge_parameters_are_equal(metadata, other.metadata)
    }
}

final class ListeningHandshake<Evidence: ListeningChallenge>: Sendable {
    private enum Stage {
        case fresh, authenticating, verified, responding, presented, declined, checking, closed
    }
    private struct State: Sendable {
        var stage = Stage.fresh
        var until = ContinuousClock.Instant.now
        var first: Evidence?

        mutating func close() {
            stage = .closed
            first = nil
        }
    }
    private let gate = OSAllocatedUnfairLock(initialState: State())
    private let lifetime: ListenerLifetime

    init(_ lifetime: ListenerLifetime) { self.lifetime = lifetime }

    func begin(until deadline: ContinuousClock.Instant) {
        gate.withLock {
            guard $0.stage == .fresh else { $0.close(); return }
            $0.until = deadline
            $0.stage = .authenticating
        }
    }

    func verify(_ accepted: Bool) -> Bool {
        gate.withLock {
            guard accepted, $0.stage == .authenticating, lifetime.valid($0.until)
            else { $0.close(); return false }
            $0.stage = .verified
            return true
        }
    }

    // Reserve the callback before inspecting external state. A concurrent
    // cancellation, ready event or nested challenge invalidates the reservation.
    // Never call Security or the channel while holding the gate.
    func respond(_ challenge: Evidence, current: () -> Bool, complete: (Bool) -> Void) -> Bool {
        let reserved = gate.withLock { state -> (allowed: Bool, first: Evidence?) in
            guard (state.stage == .verified || state.stage == .presented),
                  lifetime.valid(state.until) else { state.close(); return (false, nil) }
            state.stage = .responding
            return (true, state.first)
        }
        guard reserved.allowed, current(),
              reserved.first.map({ $0.samePeer(as: challenge) && $0.sameParameters(as: challenge) }) ?? true,
              current(), gate.withLock({ $0.stage == .responding && lifetime.valid($0.until) })
        else {
            close()
            complete(false)
            return false
        }
        complete(reserved.first == nil)
        return gate.withLock {
            guard $0.stage == .responding, lifetime.valid($0.until) else { $0.close(); return false }
            if reserved.first == nil {
                $0.first = challenge
                $0.stage = .presented
            } else {
                $0.stage = .declined
            }
            return true
        }
    }

    func finish(_ negotiated: () -> Evidence?) -> Bool {
        guard let first = gate.withLock({ state -> Evidence? in
            guard state.stage == .presented || state.stage == .declined, lifetime.valid(state.until)
            else { state.close(); return nil }
            state.stage = .checking
            return state.first
        }), let peer = negotiated(), first.samePeer(as: peer)
        else { close(); return false }
        return gate.withLock { state in
            defer { state.close() }
            return state.stage == .checking && lifetime.valid(state.until)
        }
    }

    func close() { gate.withLock { $0.close() } }
}

// One authenticated exchange is outstanding, so its trailer is the join.
// No identifier, extra request or clock synchronization crosses the wire.
struct ListenerRangeTiming {
    private var armed = false
    private var permission: RangePermission?
    private var dispatch: ContinuousClock.Instant?
    private var callback: Duration?
    private var arrival: Duration?
    private var pickup: ContinuousClock.Instant?
    private var tail: Duration?
    private var wait: Duration?
    private var requested = false
    private var server: UInt32?

    mutating func arm(_ permission: RangePermission?) {
        self = Self()
        armed = true
        self.permission = permission
    }

    // Only after ListenerRequest has validated all six fields and the range.
    mutating func sending(_ message: Data, _ operation: ListenerRequest,
                          at now: ContinuousClock.Instant) -> Data {
        guard armed, operation.payload > 0 else { return message }
        armed = false
        dispatch = now
        guard message.first == 123, permission?.claim(at: now) == true else { return message }
        requested = true
        return Data(#"{"diagnostics_v1":true,"#.utf8) + message.dropFirst()
    }

    mutating func receiveReady(at now: ContinuousClock.Instant, entered: ContinuousClock.Instant? = nil) {
        guard requested, let dispatch, arrival == nil else { return }
        if let entered {
            guard entered >= dispatch, entered <= now else { return }
            callback = dispatch.duration(to: entered)
        }
        arrival = dispatch.duration(to: now)
    }

    mutating func received(at now: ContinuousClock.Instant) {
        if let dispatch {
            wait = dispatch.duration(to: now)
            if requested { pickup = now }
            self.dispatch = nil
        }
    }

    // Strip only the requested, canonical extension from the successful
    // bounded trailer. Rust still compares every byte of the normal frame
    // against the outstanding range. Malformed or surplus fields stay put.
    mutating func normalize(_ frame: inout Data, payload: UInt32, at now: ContinuousClock.Instant = .now) {
        if let pickup, now >= pickup, tail == nil { tail = pickup.duration(to: now) }
        let offset = 8 + Int(payload)
        guard requested, payload > 0, frame.count > offset, frame.count <= offset + 512 else { return }
        let start = frame.startIndex + offset
        let prefix = #"{"diagnostics_v1":{"server_us":"#.utf8
        let trailer = frame[start...]
        guard trailer.starts(with: prefix) else { return }
        let digits = trailer.dropFirst(prefix.count).prefix(while: { (48...57).contains($0) })
        guard (1...8).contains(digits.count), digits.count == 1 || digits.first != 48,
              frame[digits.endIndex...].starts(with: #"},"ok":true,"result":{"#.utf8),
              let value = UInt32(String(decoding: digits, as: UTF8.self)), value <= 30_000_000 else { return }
        frame.removeSubrange((start + 1)..<(digits.endIndex + 2))
        server = value
    }

    func sample(accepted: Bool) -> (milliseconds: Int, split: RangeSplit?)? {
        guard let wait, wait >= .zero, wait <= .seconds(30) else { return nil }
        func micros(_ time: Duration) -> UInt32 {
            let parts = time.components
            return UInt32(parts.seconds * 1_000_000 + parts.attoseconds / 1_000_000_000_000)
        }
        var split: RangeSplit?
        if requested, accepted, let arrival, arrival >= .zero, arrival <= wait {
            let boundedTail = tail.flatMap { $0 <= .seconds(30) - wait ? micros($0) : nil }
            split = RangeSplit(wait: micros(wait), arrival: micros(arrival), server: server,
                               callback: callback.map(micros), tail: boundedTail)
        }
        return (RangeClock.milliseconds(wait), split)
    }
}

// Only the restricted listener implements timing. Local sources and
// ordinary observer adapters have no capability to send this extension.
protocol TimedListenerChannel: ListenerChannel {
    func measureFirstRange(_ permission: RangePermission?)
    func finishMeasurement(accepted: Bool) -> (milliseconds: Int, split: RangeSplit?)?
}

// A channel belongs to one signed grant. The blocking side runs on the
// listener worker only. Network callbacks never wait for the worker, and
// cancel wakes an outstanding operation without acquiring its serial queue.
final class ListenerTransport: TimedListenerChannel, @unchecked Sendable {
    let profile = ListenerProbe.Profile.listening
    let server: UInt64
    let library: String
    let session: UInt8
    private let lifetime: ListenerLifetime
    private let wire: NWConnection
    private let events = DispatchQueue(label: "MPX listening events", qos: .userInitiated)
    private let handshake: ListeningHandshake<TLSChallenge>
    private var openingPath: NWPath?
    // Options are prepared before wire exists. Avoid a cycle from wire
    // through its options back to this transport.
    private struct Owner: Sendable { weak var channel: ListenerTransport? }
    private let condition = NSCondition()
    private enum Phase { case new, opening, idle, sending, receiving, closed }
    private var phase: Phase = .new
    // Enough for 300 seconds of stereo 192 kHz PCM24 at 32 KiB per
    // exchange, with room for browsing, metadata and bounded rereads.
    private var remainingRequests = 16_384
    private var step: ListenerRequest.Step = .capabilities
    private var deadline: ContinuousClock.Instant
    private var retirement: (@Sendable () -> Void)?
    private var timer: Task<Void, Never>?
    private var chunk: Data?

    // Armed only for the first authorized range during an explicit capture.
    // Observe dispatch to the first fragment taken by the protocol reader,
    // including scheduling. This cannot identify a one-way network delay.
    private var timing: ListenerRangeTiming?

    func measureFirstRange(_ permission: RangePermission?) {
        condition.withLock {
            timing = ListenerRangeTiming()
            timing?.arm(permission)
        }
    }

    func finishMeasurement(accepted: Bool) -> (milliseconds: Int, split: RangeSplit?)? {
        condition.withLock {
            defer { timing = nil }
            return timing?.sample(accepted: accepted)
        }
    }

    init?(_ receipt: ListenerReceipt, lifetime: ListenerLifetime, key: SecKey) {
        guard lifetime.valid(lifetime.end),
              let port = NWEndpoint.Port(rawValue: receipt.port),
              let cert = SecCertificateCreateWithData(nil, receipt.client as CFData),
              let identity = SecIdentityCreate(nil, cert, key), let local = sec_identity_create(identity)
        else { return nil }
        self.lifetime = lifetime
        deadline = lifetime.end
        server = receipt.server
        library = receipt.library
        session = receipt.session
        handshake = ListeningHandshake(lifetime)
        let owner = OSAllocatedUnfairLock(initialState: Owner())
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_server_name(options, receipt.host)
        sec_protocol_options_add_tls_application_protocol(options, "mpx-listen/1")
        let trust = DispatchQueue(label: "MPX peer authentication")
        sec_protocol_options_set_verify_block(options, { _, certificate, complete in
            guard let channel = owner.withLock({ $0.channel }) else { complete(false); return }
            let valid = receipt.accepts(sec_trust_copy_ref(certificate).takeRetainedValue())
            let accepted = channel.handshake.verify(valid && channel.currentOpeningPath())
            complete(accepted)
            if !accepted { channel.cancel() }
        }, trust)
        sec_protocol_options_set_challenge_block(options, { metadata, complete in
            guard let channel = owner.withLock({ $0.channel }) else { complete(nil); return }
            let accepted = channel.handshake.respond(TLSChallenge(metadata: metadata),
                                                     current: channel.currentOpeningPath) {
                complete($0 ? local : nil)
            }
            if !accepted { channel.cancel() }
        }, trust)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.allowFastOpen = false
        parameters.includePeerToPeer = false
        parameters.prohibitExpensivePaths = true
        parameters.prohibitConstrainedPaths = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        wire = NWConnection(host: NWEndpoint.Host(receipt.host), port: port, using: parameters)
        owner.withLock { $0.channel = self }
    }

    deinit { handshake.close(); timer?.cancel(); wire.cancel() }

    private var live: Bool { phase != .closed && lifetime.valid(deadline) }
    var active: Bool { condition.withLock { live } }

    // Four queued blocks at most, plus a conservative second for startup
    // and drain. A device can still report a late or interrupted output.
    func allowsOutput(_ duration: Duration) -> Bool {
        condition.withLock {
            live && lifetime.valid(deadline, wall: Date().addingTimeInterval(1.5),
                                   now: ContinuousClock.now.advanced(by: duration + .seconds(1)))
        }
    }

    func bind(track: String, digest: String, bytes: UInt64) throws {
        try condition.withLock {
            guard live, phase == .idle, step == .preparing(track), bytes > 0, digest.utf8.count == 64
            else { throw ListenerCatalogError.retired }
            step = .ranges(track, digest, bytes)
        }
    }

    func onRetire(_ handler: @escaping @Sendable () -> Void) {
        let notify = condition.withLock {
            guard live, retirement == nil else { return true }
            retirement = handler
            return false
        }
        if notify { handler() }
    }

    func cancel() {
        condition.lock()
        guard phase != .closed else { condition.unlock(); return }
        handshake.close()
        phase = .closed
        timer?.cancel()
        timer = nil
        chunk = nil
        let callback = retirement
        retirement = nil
        condition.broadcast()
        condition.unlock()
        wire.cancel()
        callback?()
    }

    // Caller holds condition. Deadlines are absolute, never per fragment.
    private func limit(_ seconds: Int) {
        deadline = min(lifetime.end, ContinuousClock.now.advanced(by: .seconds(seconds)))
        timer?.cancel()
        timer = Task.detached { [weak self, deadline] in
            // A forward wall-clock adjustment may invalidate a grant
            // while blocked on a read or while the results page is idle.
            while !Task.isCancelled {
                let wake = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(250)))
                do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
                guard let self else { return }
                if !self.active { self.cancel(); return }
                if self.condition.withLock({ self.deadline != deadline }) { return }
            }
        }
    }

    // Each transport owns exactly one NWConnection. Pin the path at server
    // verification and check it again before every certificate response.
    private func currentOpeningPath() -> Bool {
        guard let path = wire.currentPath, path.status == .satisfied,
              !path.isExpensive, !path.isConstrained, !path.usesInterfaceType(.cellular),
              path.localEndpoint != nil, path.remoteEndpoint != nil else { return false }
        return condition.withLock {
            guard live, phase == .opening else { return false }
            if let openingPath { return path == openingPath }
            openingPath = path
            return true
        }
    }

    private func negotiatedPeer() -> TLSChallenge? {
        guard let tls = wire.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              currentOpeningPath() else { return nil }
        let metadata = tls.securityProtocolMetadata
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13,
              let name = sec_protocol_metadata_get_negotiated_protocol(metadata),
              String(cString: name) == "mpx-listen/1" else { return nil }
        return TLSChallenge(metadata: metadata)
    }

    private func admit() {
        guard handshake.finish(negotiatedPeer), currentOpeningPath() else { cancel(); return }
        condition.lock()
        guard live, phase == .opening else { condition.unlock(); cancel(); return }
        phase = .idle
        condition.signal()
        condition.unlock()
        receive()
    }

    // Keep one read outstanding even between requests so an EOF during a
    // pause or output drain retires the player. Never queue two fragments.
    private func receive() {
        wire.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, eof, error in
            // One receive can be outstanding before a timing request is armed.
            // Read the clock before waiting. Only bind it after validation.
            let entered = ContinuousClock.now
            guard let self else { return }
            self.condition.lock()
            guard error == nil, !eof, let data, (1...32768).contains(data.count),
                  self.live, self.phase == .sending || self.phase == .receiving, self.chunk == nil
            else { self.condition.unlock(); self.cancel(); return }
            self.timing?.receiveReady(at: .now, entered: entered)
            self.chunk = data
            self.condition.signal()
            self.condition.unlock()
        }
    }

    private func take(_ bytes: UnsafeMutablePointer<UInt8>, _ capacity: UInt32) -> Int32 {
        condition.lock()
        while live && phase == .receiving && chunk == nil { condition.wait() }
        guard live, phase == .receiving, let fragment = chunk, fragment.count <= capacity
        else { condition.unlock(); return -1 }
        timing?.received(at: .now)
        chunk = nil
        condition.unlock()
        fragment.copyBytes(to: bytes, count: fragment.count)
        receive()
        return Int32(fragment.count)
    }

    private static let read: mpx_receive_chunk = { context, bytes, capacity in
        guard let context, let bytes else { return -1 }
        return Unmanaged<ListenerTransport>.fromOpaque(context).takeUnretainedValue().take(bytes, capacity)
    }

    private func start() {
        phase = .opening
        limit(10)
        handshake.begin(until: deadline)
        wire.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let changed = self.condition.withLock { self.openingPath.map { $0 != path } ?? false }
            if changed { self.cancel() }
        }
        wire.stateUpdateHandler = { [weak self] state in
            switch state {
            case .setup, .preparing: break
            case .ready: self?.admit()
            case .failed, .cancelled, .waiting: self?.cancel()
            @unknown default: self?.cancel()
            }
        }
        wire.start(queue: events)
    }

    func exchange(_ request: Data, limit capacity: Int) throws -> Data {
        var delivered = false
        defer { if !delivered { cancel() } }
        condition.lock()
        guard live, remainingRequests > 0, phase == .new || phase == .idle,
              let operation = ListenerRequest(request, limit: capacity, session: session, step: step)
        else { condition.unlock(); throw ListenerCatalogError.retired }
        remainingRequests -= 1
        if phase == .new { start() }
        while live && phase == .opening { condition.wait() }
        guard live, phase == .idle, chunk == nil else { condition.unlock(); throw ListenerCatalogError.retired }
        phase = .sending
        limit(operation.seconds)
        let content = timing?.sending(request, operation, at: .now) ?? request
        wire.send(content: content, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.condition.lock()
            guard error == nil, self.live, self.phase == .sending
            else { self.condition.unlock(); self.cancel(); return }
            self.phase = .receiving
            self.condition.signal()
            self.condition.unlock()
        })
        while live && phase == .sending { condition.wait() }
        let authorized = live && phase == .receiving
        condition.unlock()
        guard authorized else { throw ListenerCatalogError.retired }
        var reply = Data(count: capacity)
        let count = reply.withUnsafeMutableBytes { raw in
            mpx_stream_receive(Unmanaged.passUnretained(self).toOpaque(), Self.read, operation.payload,
                               raw.bindMemory(to: UInt8.self).baseAddress, UInt32(capacity))
        }
        condition.lock()
        defer { condition.unlock() }
        guard count > 0, count <= capacity, live, phase == .receiving, chunk == nil
        else { throw ListenerCatalogError.retired }
        reply.count = Int(count)
        if content.count != request.count { timing?.normalize(&reply, payload: operation.payload) }
        step = operation.next
        phase = .idle
        limit(60)
        delivered = true
        return reply
    }
}


extension ListenerTransport: ListenerSearchAllowance {
    var remainingSearchRequests: Int { condition.withLock { live ? remainingRequests : 0 } }
}
