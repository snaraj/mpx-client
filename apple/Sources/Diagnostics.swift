import Foundation
import Observation
import os

enum RangeClock {
    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

// A revocable permission shared with the range worker. A request already
// dispatched cannot be recalled. The response never extends permission.
final class RangePermission: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: true)
    let end: ContinuousClock.Instant
    init(end: ContinuousClock.Instant) { self.end = end }
    func revoke() { pending.withLock { $0 = false } }
    func claim(at now: ContinuousClock.Instant) -> Bool {
        pending.withLock { available in
            defer { available = false }
            return available && now < end
        }
    }
}

// Only an accepted, explicitly requested range needs this immutable detail.
// Keep the common record small, including the 480 slots reserved at start.
final class RangeSplit: Sendable {
    let wait: UInt32
    let arrival: UInt32
    let server: UInt32?

    let callback: UInt32?
    let tail: UInt32?

    init(wait: UInt32, arrival: UInt32, server: UInt32?, callback: UInt32? = nil, tail: UInt32? = nil) {
        self.wait = wait
        self.arrival = arrival
        self.server = server
        self.callback = callback
        self.tail = tail
    }

    var paired: Bool {
        guard let server, arrival <= wait else { return false }
        // Server handling must end before the receive callback starts.
        return server <= (callback ?? arrival) && (callback ?? arrival) <= arrival
    }
    var label: String {
        guard let server else { return "server time absent" }
        guard paired else { return "inconsistent server time" }
        return "\(server) µs server · \(arrival - server) µs path and scheduling · \(wait - arrival) µs reader"
    }
    var fields: String {
        var first = #","wait_us":\#(wait),"client_us":\#(wait - min(arrival, wait))"#
        if let callback, callback <= arrival, arrival <= wait {
            first += #","handoff_us":\#(arrival - callback)"#
        }
        if let tail { first += #","frame_tail_us":\#(tail)"# }
        guard let server else { return first + #","timing":"absent""# }
        guard paired else { return first + #","timing":"inconsistent""# }
        return first + #","timing":"paired","server_us":\#(server),"residual_us":\#(arrival - server)"#
    }
}

/// Only fixed codes cross the boundary from playback to a report.
enum PlaybackStage: String, Sendable {
    case play = "play.requested", resume = "play.resume", seek = "play.seek"
    case pause = "play.paused", interrupted = "play.interrupted", end = "play.end"
    case route = "output.route", publication = "catalog.changed", stale = "catalog.stale"
    case selection = "selection.accepted", pageWait = "selection.page", revisit = "selection.revisit"
    case catalog = "catalog.load", prepare = "stream.prepare", probe = "stream.probe"
    case firstByte = "range.first_fragment", session = "stream.session", open = "input.open", first = "decode.first_pcm"
    case refill = "input.refill", read = "input.read", admission = "output.admission"
    case ready = "output.open", start = "output.start", progress = "render.progress"
    case drain = "output.drain", low = "queue.low", empty = "queue.empty"
    case engine = "output.engine", alreadyPlaying = "play.in_progress"

}

enum PlaybackResult: String, Sendable {
    case pending, ok, failed, cancelled, unavailable, rejected, invalid
    var failed: Bool { self == .failed || self == .unavailable || self == .rejected || self == .invalid }
}

struct PlaybackAttempt: Equatable, Sendable {
    fileprivate let owner: UUID
    fileprivate let epoch: UInt64
    fileprivate let number: Int

    @MainActor func record(_ stage: PlaybackStage, _ result: PlaybackResult = .ok, queued: Int? = nil) {
        PlaybackJournal.shared.add(self, stage, result, queued: queued)
    }
}

// Only the current output visit can adopt a fresh attempt. The owner checks
// its existing playback token before the journal reserves an operation.
@MainActor protocol PlaybackCaptureTarget: AnyObject {
    func attachCapture(for token: UUID, make: () -> PlaybackAttempt?)
}

struct PlaybackRecord: Identifiable, Sendable {
    let id: Int
    let time: ContinuousClock.Instant
    let op: Int
    let stage: PlaybackStage
    let result: PlaybackResult
    let queued: UInt8?
    let duration: UInt32?
    let split: RangeSplit?

    var fields: String {
        var text = #""event":"\#(stage.rawValue)","result":"\#(result.rawValue)""#
        if let duration { text += #","duration_ms":\#(duration)"# }
        if let queued { text += #","q":\#(queued)"# }
        if let split { text += split.fields }
        return text
    }

    var label: String {
        var text = stage.rawValue + " · " + result.rawValue
        if let queued { text += " · \(queued) queued" }
        if let duration { text += " · \(duration) ms wait" }
        if let split { text += " · \(split.label)" }
        return text
    }

    var explanation: String {
        if result.failed {
            switch stage {
            case .route: return "The audio output route became unavailable."
            case .publication: return "The library changed during the request."
            case .stale: return "The original library selection could not be confirmed."
            case .catalog: return "The library request failed."
            case .pageWait: return "The next page could not load while a selection waited."
            case .revisit: return "The player could not confirm the selection on the earlier page."
            case .prepare: return "The selected recording could not be prepared."
            case .probe: return "The player could not read or validate the stream format."
            case .session: return "The listening session became unavailable."
            case .open: return "The player could not open the input."
            case .read, .refill: return "Reading or decoding the next block failed."
            case .admission: return "The stream could not authorize the queued blocks."
            case .ready: return "The audio output could not be opened."
            case .start: return "The audio engine could not start."
            case .engine: return "The audio engine stopped unexpectedly."
            case .empty: return "The output queue ran out of blocks before the end."
            default: return "Playback failed."
            }
        }
        switch stage {
        case .start: return "Output started. Sound at the speakers is unconfirmed."
        case .progress: return "The player reported its first completed block."
        case .drain where result == .ok, .end where result == .ok: return "Playback finished."
        case .pause: return "Playback paused."
        case .interrupted: return "Playback was interrupted."
        default: return label
        }
    }

    func elapsed(from start: ContinuousClock.Instant) -> Int {
        RangeClock.milliseconds(start.duration(to: time))
    }
}

struct PlaybackReport: Sendable {
    fileprivate let owner: UUID
    let epoch: UInt64
    var records: [PlaybackRecord]
    let lost: Int
    let critical: Int
    let suppressed: Int
    let expired: Int

    // IDs and times belong to this export alone. No user-supplied strings.
    func jsonLines() -> String {
        let prefix = "{\"v\":1,\"src\":\"client\",\"seq\":"
        var lines = prefix + "0,\"ms\":0,\"op\":0,\"event\":\"capture.begin\"}\n"
        var operations = [Int: Int]()
        var elapsed = 0
        for (index, row) in records.enumerated() {
            let op = operations[row.op] ?? (operations.count + 1)
            operations[row.op] = op
            elapsed = row.elapsed(from: records[0].time)
            lines += prefix + "\(index + 1),\"ms\":\(elapsed),\"op\":\(op),"
            lines += row.fields
            lines += "}\n"
        }
        lines += prefix + "\(records.count + 1),\"ms\":\(elapsed),\"op\":0,\"event\":\"capture.end\","
        lines += "\"lost\":\(lost),\"overwritten\":\(lost),\"critical_lost\":\(critical),\"contended\":0,\"writer_dropped\":0,"
        lines += "\"expired\":\(expired),\"suppressed\":\(suppressed),\"complete\":\(lost == 0 && expired == 0)}\n"
        return lines
    }
}

/// Main-actor transition log. No render callback touches this store.
@MainActor @Observable final class PlaybackJournal {
    static let shared = PlaybackJournal()
    enum Mode { case off, recording, stopped }
    private(set) var mode = Mode.off
    #if os(macOS)
    let live = LiveEvidence()

    func grantLive() {
        refresh()
        guard mode == .recording else { return }
        live.grant(at: now())
    }

    func revokeLive() { live.revoke(at: now()) }
    #endif

    private(set) var permission: RangePermission?

    // Replacing a connection invalidates both a pending confirmation and
    // an armed request. This in-process key never enters an evidence row.
    private(set) var timingSource: UUID?

    func offerTiming(for source: UUID) {
        cancelTiming()
        timingSource = source
    }

    func withdrawTiming(for source: UUID) {
        guard timingSource == source else { return }
        cancelTiming()
        timingSource = nil
    }

    func allowTiming(for source: UUID) {
        refresh()
        guard mode == .recording, timingSource == source, let deadline else { return }
        cancelTiming()
        permission = RangePermission(end: min(deadline, now() + .seconds(120)))
    }

    func cancelTiming() {
        permission?.revoke()
        permission = nil
    }

    func timing(for attempt: PlaybackAttempt, source: UUID) -> RangePermission? {
        refresh()
        guard mode == .recording, attempt.owner == owner, attempt.epoch == epoch, source == timingSource else { return nil }
        return permission
    }

    private func revoke() {
        cancelTiming()
        #if os(macOS)
        revokeLive()
        #endif
    }
    // Epochs and operation numbers can coincide across independent journals.
    // This local identity never enters reports on disk or the live pipe.
    private let owner = UUID()
    private(set) var epoch: UInt64 = 0
    private(set) var deadline: ContinuousClock.Instant?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var store: Store?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    private final class Store {
        // Preserve the first fault and its lead-in after ring wrap.
        var rows = [PlaybackRecord?](repeating: nil, count: 480)
        var pinned = [PlaybackRecord]()
        var head = 0, count = 0, next = 0, operations = 0
        var lost = 0, critical = 0, expired = 0, suppressed = 0

        init() { pinned.reserveCapacity(32) }

        func expire(_ now: ContinuousClock.Instant) {
            let oldest = now - .seconds(300)
            while let first = pinned.first, first.time <= oldest {
                if first.id <= next - count { expired += 1 }
                pinned.removeFirst()
            }
            while count > 0, let first = rows[head], first.time <= oldest {
                rows[head] = nil
                head = (head + 1) % rows.count
                count -= 1
                expired += 1
            }
        }

        func append(_ op: Int, _ stage: PlaybackStage, _ result: PlaybackResult,
                    _ queued: UInt8?, _ duration: UInt32?, _ time: ContinuousClock.Instant,
                    _ split: RangeSplit?) -> PlaybackRecord? {
            if count > 0, let last = rows[(head + count - 1) % rows.count],
               last.op == op, last.stage == stage, last.result == result, last.queued == queued {
                suppressed = min(suppressed + 1, Int(Int32.max))
                return nil
            }
            if count == rows.count {
                if let old = rows[head], !pinned.contains(where: { $0.id == old.id }) {
                    lost += 1
                    if old.result.failed { critical += 1 }
                }
                head = (head + 1) % rows.count
                count -= 1
            }
            next += 1
            let row = PlaybackRecord(id: next, time: time, op: op, stage: stage, result: result, queued: queued, duration: duration, split: split)
            rows[(head + count) % rows.count] = row
            count += 1
            if result.failed && pinned.isEmpty {
                for index in max(0, count - 32)..<count {
                    if let entry = rows[(head + index) % rows.count] { pinned.append(entry) }
                }
            }
            return row
        }
    }

    // The app has one active player. Keep no history, user data or strong
    // reference while off. Never retag an old attempt or grant timing here.
    @ObservationIgnored private weak var target: (any PlaybackCaptureTarget)?
    @ObservationIgnored private var playback: UUID?

    func follow(_ target: any PlaybackCaptureTarget, playback: UUID) {
        self.target = target
        self.playback = playback
    }

    // A selection can finish preparing after recording was enabled or
    // cleared. Never move its old measurements into the new epoch.
    func continuing(_ attempt: PlaybackAttempt?) -> PlaybackAttempt? {
        guard mode == .recording else { return nil }
        if let attempt {
            guard attempt.owner == owner else { return nil }
            if attempt.epoch == epoch { return attempt }
        }
        return begin(.alreadyPlaying, .ok)
    }

    private func rebind(_ make: () -> PlaybackAttempt?) {
        guard let playback else { return }
        target?.attachCapture(for: playback, make: make)
    }

    func start(inProgress: Bool = false) {
        disable()
        mode = .recording
        store = Store()
        deadline = now() + .seconds(900)
        if inProgress { rebind { begin(.alreadyPlaying, .ok) } }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                self.refresh()
            }
        }
    }

    func stop() {
        guard mode == .recording else { return }
        revoke()
        mode = .stopped
        rebind { nil }
        deadline = min(now(), deadline ?? now()) + .seconds(300)
        refresh()
    }

    func clear() {
        revoke()
        refresh()
        if mode == .recording {
            epoch &+= 1
            store = Store()
            // Keep the new window empty until the next observation.
            rebind { reserve() }
        } else { disable() }
    }

    func disable() {
        revoke()
        epoch &+= 1
        timer?.cancel()
        timer = nil
        store = nil
        deadline = nil
        mode = .off
        rebind { nil }
    }

    func refresh() {
        guard let deadline else { return }
        let time = now()
        if let permission, time >= permission.end { cancelTiming() }
        #if os(macOS)
        live.expire(at: time)
        #endif
        if time >= deadline {
            if mode == .recording { stop() } else { disable() }
        }
        store?.expire(time)
    }

    private func reserve() -> PlaybackAttempt? {
        guard mode == .recording, let store else { return nil }
        store.operations += 1
        return PlaybackAttempt(owner: owner, epoch: epoch, number: store.operations)
    }

    // A new phase may begin after Clear or after recording was enabled.
    // In that case keep only this phase, with no earlier tap or elapsed time.
    func step(_ stage: PlaybackStage, after previous: PlaybackAttempt?) -> PlaybackAttempt? {
        guard let previous else { return begin(stage) }
        guard previous.owner == owner else { return nil }
        guard previous.epoch == epoch else { return begin(stage) }
        add(previous, stage, .pending)
        return mode == .recording ? previous : nil
    }

    func begin(_ stage: PlaybackStage = .play, _ result: PlaybackResult = .pending) -> PlaybackAttempt? {
        guard mode == .recording else { return nil }
        refresh()
        guard let attempt = reserve() else { return nil }
        add(attempt, stage, result)
        return attempt
    }

    func add(_ attempt: PlaybackAttempt, _ stage: PlaybackStage, _ result: PlaybackResult,
             queued: Int? = nil, duration: Int? = nil, split: RangeSplit? = nil) {
        guard mode == .recording, attempt.owner == owner, epoch == attempt.epoch else { return }
        refresh()
        guard mode == .recording else { return }
        let depth = queued.map { UInt8(clamping: min(4, $0)) }
        let delay = duration.map { UInt32(clamping: min(300_000, $0)) }
        guard let row = store?.append(attempt.number, stage, result, depth, delay, now(), split) else { return }
        #if os(macOS)
        if live.state == .sharing { live.publish(row) }
        #else
        _ = row
        #endif
    }

    func snapshot() -> PlaybackReport? {
        refresh()
        guard let store else { return nil }
        var rows = store.pinned.filter { $0.id <= store.next - store.count }
        rows.reserveCapacity(rows.count + store.count)
        for index in 0..<store.count {
            if let row = store.rows[(store.head + index) % store.rows.count] { rows.append(row) }
        }
        return PlaybackReport(owner: owner, epoch: epoch, records: rows, lost: store.lost, critical: store.critical,
                              suppressed: store.suppressed, expired: store.expired)
    }

    func current(_ report: PlaybackReport) -> Bool {
        refresh()
        guard report.owner == owner, epoch == report.epoch, let first = report.records.first else { return false }
        return first.time > now() - .seconds(300)
    }
}
