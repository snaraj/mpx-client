import AVFoundation
import CryptoKit
import Foundation
import ImageIO

// Recorded synthetic observer metadata. The range fixture is generated
// independently and never opens a file or a socket for the selected copy.
private final class StreamScript: ListenerChannel, @unchecked Sendable {
    let server: UInt64
    let library = "demo"
    let session: UInt8 = 2
    private let replies: [Data]
    private let track: String
    private let digest: String
    let media: Data
    private let mime: String
    private let lock = NSLock()
    private var live = true
    private var retired: (@Sendable () -> Void)?
    private var changeOnRelease = false
    private var next = 0
    private var trace: [UInt64] = []
    private let hold: Int?
    private let holdPage: Bool
    private let holdDetail: Bool
    private let delayRetiredReply: Bool
    var requestCount: Int { lock.withLock { next } }
    private let fail: Int?
    let release = DispatchSemaphore(value: 0)

    var active: Bool { lock.withLock { live } }
    private var allowance: Duration = .seconds(1)
    private var deniedCheck: Int?
    private var checks: [Duration] = []
    var admissions: [Duration] { lock.withLock { checks } }
    func denyOutput(at check: Int) { lock.withLock { deniedCheck = check } }
    func limit(_ value: Duration) { lock.withLock { allowance = value } }
    func allowsOutput(_ duration: Duration) -> Bool {
        lock.withLock {
            checks.append(duration)
            if checks.count == deniedCheck { allowance = .zero }
            return live && allowance >= duration
        }
    }

    var offsets: [UInt64] { lock.withLock { trace } }

    // Twelve fixed 4096-sample FLAC blocks of stereo silence. Verbatim
    // subframes force multiple 32 KiB exchanges. Per-frame tuples contain
    // header CRC-8 and big-endian CRC-16, computed independently with
    // polynomials 0x07 and 0x8005, then checked by zero-remainder division.
    private static func verbatimBlocks(_ bits: Int) -> Data {
        let checks: [(UInt8, UInt8, UInt8)] = bits == 16 ? [
            (194, 32, 233), (197, 230, 44), (204, 45, 102), (203, 235, 163),
            (222, 59, 247), (217, 253, 50), (208, 54, 120), (215, 240, 189),
            (250, 22, 213), (253, 208, 16), (244, 27, 90), (243, 221, 159)
        ] : [
            (150, 127, 1), (145, 100, 31), (152, 73, 61), (159, 82, 35),
            (138, 19, 121), (141, 8, 103), (132, 37, 69), (131, 62, 91),
            (174, 167, 241), (169, 188, 239), (160, 145, 205), (167, 138, 211)
        ]
        let silence = Data([2]) + Data(count: 4096 * (bits / 8))
        var frames = Data()
        for (index, crc) in checks.enumerated() {
            frames += Data([255, 248, 201, bits == 16 ? 24 : 28, UInt8(index), crc.0])
            frames += silence
            frames += silence
            frames += Data([crc.1, crc.2])
        }
        return frames
    }

    init(_ server: UInt64, hold: Int? = nil, fail: Int? = nil, holdPage: Bool = false, revisit: Bool = false,
         holdDetail: Bool = false, delayRetiredReply: Bool = false, flac: Int? = nil,
         truncated: Bool = false, longFlac: Bool = false, picture: Data? = nil,
         changeRevisit: Bool = false) throws {
        self.holdDetail = holdDetail
        self.delayRetiredReply = delayRetiredReply
        self.holdPage = holdPage
        self.server = server
        self.hold = hold
        self.fail = fail
        func response(_ file: String, _ index: Int) throws -> Data {
            let url = URL(fileURLWithPath: "fixtures/\(file)-v1.jsonl")
            let line = try Data(contentsOf: url).split(separator: 10)[index - 1]
            let row = try JSONSerialization.jsonObject(with: line) as! [String: Any]
            return try JSONSerialization.data(withJSONObject: row["reply"]!, options: .sortedKeys) + Data([10])
        }
        let detail = try response("playlist", 19)
        let envelope = try JSONSerialization.jsonObject(with: detail) as! [String: Any]
        let copy = envelope["result"] as! [String: Any]
        track = revisit ? String(format: "%032x", 7) : copy["id"] as! String
        var script = try [response("playlist", 1), response("listener", 6)]
        let search = try response("playlist", 3)
        if let bits = flac {
            // 44.1 kHz, stereo, fixed 4096-frame blocks, known total.
            precondition(bits == 16 || bits == 24)
            var file = Data("fLaC".utf8)
            file += Data([128, 0, 0, 34, 16, 0, 16, 0, 0, 0, 0, 0, 0, 0, 10, 196])
            file += bits == 16 ? Data([66, 240]) : Data([67, 112])
            file += Data([0, 0, longFlac ? 192 : 16, 0]) + Data(count: 16)
            if let picture {
                file[4] = 0
                file.append(picture)
            }
            if longFlac {
                file += Self.verbatimBlocks(bits)
            } else {
                // One fixed block, two constant subframes and precomputed CRCs.
                file += bits == 16 ? Data([255, 248, 201, 24, 0, 194, 0, 0, 0, 0, 0, 0, 184, 238])
                    : Data([255, 248, 201, 28, 0, 150, 0, 0, 0, 0, 0, 0, 0, 0, 160, 235])
            }
            if truncated { file.removeLast() }
            media = file
            digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
            mime = "audio/flac"
            var entry = copy
            entry["audio"] = ["codec": "flac", "bits": bits, "channels": 2, "sample_rate": 44100] as [String: Any]
            entry["mime"] = mime
            entry["size"] = file.count
            entry["sha256"] = digest
            let prepared = try JSONSerialization.data(withJSONObject: ["ok": true, "result": entry])
            entry["tags"] = nil
            entry["catalog_generation"] = String(repeating: "d", count: 64)
            let result: [String: Any] = ["items": [entry], "next": NSNull()]
            let page = try JSONSerialization.data(withJSONObject: ["ok": true, "result": result])
            replies = script + [page + Data([10]), prepared + Data([10])]
            return
        }
        digest = copy["sha256"] as! String
        mime = "audio/wav"
        if holdPage {
            typealias Fields = [String: Any]
            let root = try JSONSerialization.jsonObject(with: search) as! Fields
            let row = ((root["result"] as! Fields)["items"] as! [Fields])[0]
            func page(_ range: ClosedRange<Int>, _ next: Any, changed: Bool = false) throws -> Data {
                let items = range.map { index in
                    var item = row
                    if index <= 32 { item["id"] = String(format: "%032x", index) }
                    item["seq"] = index
                    if index == 32 { item["album"] = changed ? "Different album" : "Other album" }
                    return item
                }
                return try JSONSerialization.data(withJSONObject: ["ok": true, "result": ["items": items, "next": next]]) + Data([10])
            }
            var prepared = copy
            prepared["seq"] = revisit ? 7 : 33
            prepared["id"] = track
            let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "result": prepared]) + Data([10])
            script += try [page(1...32, 32), page(33...33, NSNull())]
            if revisit { script.append(try page(1...32, 32, changed: changeRevisit)) }
            script.append(reply)
        } else {
            script += [search, detail]
        }
        replies = script
        var wave = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { wave.append(contentsOf: $0) }
        }
        put(UInt32(705636))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16)); put(UInt16(1)); put(UInt16(2))
        put(UInt32(44100)); put(UInt32(176400)); put(UInt16(4)); put(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        put(UInt32(705600))
        media = wave + Data(count: 705600)
    }

    func cancel() {
        let notify = lock.withLock {
            live = false
            defer { retired = nil }
            return retired
        }
        if !delayRetiredReply { release.signal() }
        notify?()
    }

    func onRetire(_ handler: @escaping @Sendable () -> Void) {
        let ready = lock.withLock {
            guard live else { return false }
            retired = handler
            return true
        }
        if !ready { handler() }
    }

    // Delay only notification. Revocation itself remains immediate.
    func stagePageFailure(changed: Bool, delayed: Bool) -> (@Sendable () -> Void)? {
        lock.withLock {
            changeOnRelease = changed
            guard delayed else { return nil }
            defer { retired = nil }
            return retired
        }
    }

    func exchange(_ request: Data, limit: Int) throws -> Data {
        let index = lock.withLock {
            defer { next += 1 }
            return next
        }
        if (holdPage && index == 3) || (holdDetail && index == replies.count - 1) {
            guard release.wait(timeout: .now() + 5) == .success else { throw LocalError.file }
        }
        if holdPage && index == 4 && replies.count == 6 {
            guard release.wait(timeout: .now() + 5) == .success else { throw LocalError.file }
            if lock.withLock({ changeOnRelease }) { throw ListenerCatalogError.changed }
            let fields = try JSONSerialization.jsonObject(with: request) as! [String: Any]
            precondition(fields["op"] as? String == "search" && fields["after"] == nil)
        }
        if holdPage && index == replies.count - 1 {
            let fields = try JSONSerialization.jsonObject(with: request) as! [String: Any]
            precondition(fields["op"] as? String == "detail" && fields["track"] as? String == track)
        }
        if index < replies.count { return replies[index] }
        let fields = try JSONSerialization.jsonObject(with: request) as! [String: Any]
        precondition(fields["op"] as? String == "read_binary" && fields["protocol"] as? Int == 1)
        precondition(fields["track"] as? String == track && fields["sha256"] as? String == digest)
        let offset = fields["offset"] as! Int
        let count = fields["count"] as! Int
        precondition(count + 520 == limit && offset + count <= media.count)
        let number = lock.withLock { trace.append(UInt64(offset)); return trace.count }
        if hold == number {
            guard release.wait(timeout: .now() + 5) == .success else { throw LocalError.file }
        }
        // Deliberately return a late reply after cancel to test the reader too.
        var frame = Data([0, 77, 80, 88])
        withUnsafeBytes(of: UInt32(count).bigEndian) { frame.append(contentsOf: $0) }
        frame += media[offset..<(offset + count)]
        let trailer = #"{"ok":true,"result":{"mime":"\#(mime)","offset":\#(offset),"sha256":"\#(digest)","size":\#(media.count),"track":"\#(track)"}}"#
        frame.append(contentsOf: (trailer + "\n").utf8)
        if fail == number { frame.removeLast() }
        return frame
    }
}

@MainActor
private final class StreamOutput: ListenerOutput {
    var position: Double? = 0
    var callbacks: [(Output.Event) -> Void] = []
    var starts: [Double] = []
    var stops = 0
    private var recording: ListenerRecording?
    func play(stream: ListenerStream, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        starts.append(seconds)
        callbacks.append(notify)
        recording = stream.recording
        notify(.started("synthetic"))
    }
    func stop(discardGraph: Bool) {
        recording?.cancelPending()
        recording = nil
        stops += 1
    }
}

@MainActor
private final class PreviewProbe: PreviewOutput, PlaybackOutput {
    var position: Double?
    var starts: [Double] = []
    var callbacks: [(Output.Event) -> Void] = []
    var discards: [Bool] = []
    var source: LocalFLAC?
    var onStop: (() -> Void)?

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        preconditionFailure("Shelf started during preview")
    }

    func play(preview: LocalFLAC, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        source = preview
        starts.append(seconds)
        callbacks.append(notify)
    }

    func stop(discardGraph: Bool) {
        source?.cancelPending()
        source = nil
        discards.append(discardGraph)
        let action = onStop
        onStop = nil
        action?()
    }
}

@MainActor
enum ListenerStreamTests {
    // A fully local script drives the actual results and transport views.
    // No sound or network request is possible through this output.
    static func preview(paused: Bool) async throws -> ListenerPlayer {
        let player = ListenerPlayer(output: StreamOutput())
        let source = try StreamScript(1, holdPage: !paused)
        await player.connect(source, label: "Demo")
        guard player.phase == .results, let first = player.rows.first else { throw LocalError.format }
        if paused {
            await player.select(first)
            player.pause()
            guard player.phase == .paused else { throw LocalError.output }
        }
        return player
    }

    private static func waitUntil(_ done: @MainActor () -> Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(3))
        while !done() {
            guard .now < stop else { throw LocalError.output }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    static func midPlayDiagnostics() async throws {
        let journal = PlaybackJournal.shared
        journal.disable()
        defer { journal.disable() }
        let sink = StreamOutput()
        let player = ListenerPlayer(output: sink)
        await player.connect(try StreamScript(1), label: "Demo")
        await player.select(player.rows[0])
        precondition(player.active && journal.snapshot() == nil)
        journal.start(inProgress: player.active)
        player.attachCapture(for: UUID()) { preconditionFailure("Attached a stale playback token") }
        player.receive(.unplugged)
        let rows = journal.snapshot()!.records
        precondition(rows.map(\.stage) == [.alreadyPlaying, .route, .interrupted, .end])
        precondition(rows[1].result == .unavailable && Set(rows.map(\.op)).count == 1)

        journal.disable()
        let pending = try StreamScript(2, holdDetail: true)
        await player.connect(pending, label: "Private label")
        let task = Task { await player.select(player.rows[0]) }
        try await waitUntil { pending.requestCount == 4 }
        journal.start(inProgress: player.active)
        pending.release.signal()
        await task.value
        precondition(journal.snapshot()!.records.map(\.stage) == [.alreadyPlaying, .start])
        journal.clear()
        sink.callbacks[0](.failed)
        precondition(journal.snapshot()!.records.isEmpty)
        player.pause()
        precondition(journal.snapshot()!.records.map(\.stage) == [.pause])
        player.play()
        journal.stop()
        let frozen = journal.snapshot()!.jsonLines()
        player.pause()
        player.play()
        precondition(journal.snapshot()!.jsonLines() == frozen)
        journal.disable()
        journal.start(inProgress: player.active)
        sink.callbacks[2](.failed)
        precondition(player.active)
        sink.callbacks[3](.failed)
        let report = journal.snapshot()!
        precondition(report.records.map(\.stage) == [.alreadyPlaying, .end])
        precondition(report.records.last?.result == .failed && !report.jsonLines().contains("Private label"))
        journal.start(inProgress: true) // Stale view after teardown.
        precondition(journal.snapshot()!.records.isEmpty)
        print("PASS mid-play capture, pending preparation, replacement, clear, freeze and re-enable")
    }

    enum AdmissionFailure: Error { case scheduling, drain }

    // Drive the real graph with silent WAV ranges. The decisions are indexed
    // by output action, so a slow engine start cannot move a denial earlier.
    static func outputAdmission() async throws {
        enum Transition { case started, failed, ended }
        let fill: [Duration] = [100, 200, 300, 400, 400, 400].map { .milliseconds($0) }
        // Finish exactly four blocks in the control. A separate one-block
        // drain cannot be rescued by a refill check after revocation.
        let runs: [(Int?, Bool)] = [(1, false), (4, false), (5, false), (6, false),
                                   (nil, false), (nil, true)]
        for (denied, revoke) in runs {
            let source = try StreamScript(1)
            let output = Output()
            defer { output.stop(); source.cancel() }
            let recording = try await ListenerWorker().run {
                let catalog = try ListenerCatalog(channel: source)
                guard let row = try catalog.search("").first else { throw LocalError.file }
                return try catalog.prepare(row)
            }
            let stream = try await recording.open()
            let attempt = recording.attempt
            var events: [Transition] = []
            var initial: [Duration] = []
            if let denied { source.denyOutput(at: denied) }
            let journal = PlaybackJournal.shared
            journal.start()
            defer { journal.disable() }
            output.attempt = journal.begin()
            output.play(stream: stream, seconds: revoke ? 3.95 : 3.6) { event in
                if events.isEmpty { initial = source.admissions }
                switch event {
                case .started:
                    events.append(.started)
                    if revoke { source.cancel() }
                case .failed: events.append(.failed)
                case .ended: events.append(.ended)
                }
            }
            try await waitUntil { !events.isEmpty }
            let expected = revoke ? Array(repeating: Duration.milliseconds(100), count: 3)
                                  : Array(fill.prefix(denied ?? fill.count))
            guard initial == expected,
                  events.first == (denied == nil ? .started : .failed) else {
                throw AdmissionFailure.scheduling
            }
            if denied == nil { try await waitUntil { events.count >= 2 } }
            guard events == (denied == nil ? [.started, revoke ? .failed : .ended] : [.failed]),
                  attempt != recording.attempt, output.position == nil else {
                throw AdmissionFailure.drain
            }
            let observed = journal.snapshot()!.records
            if denied != nil {
                precondition(observed.last?.stage == .admission && observed.last?.result == .failed)
                precondition(!observed.contains { $0.stage == .start })
            } else if revoke {
                precondition(observed.last?.stage == .session && observed.last?.result == .unavailable)
            } else {
                precondition(observed.last?.stage == .drain && !observed.contains { $0.result.failed })
            }
        }
        print("Listener output rejected denied scheduling and startup, then stopped on retirement.")
    }

    private static func catalogEvents() async throws {
        let journal = PlaybackJournal.shared
        defer { journal.disable() }
        enum End: CaseIterable { case cancellation, retirement, change }
        for delayed in [false, true] {
            for end in End.allCases {
                for which in 0..<3 {
                    journal.disable()
                    let channel = try StreamScript(20, holdPage: true, revisit: true)
                    let player = ListenerPlayer(output: StreamOutput())
                    await player.connect(channel, label: "Demo")
                    let first = player.page!, key = player.generation
                    channel.release.signal()
                    await player.load(.next(first), source: key, displayed: first.id)
                    let page = player.page!
                    let actions: [ListenerPageRequest] = [.search("Secret query"), .first(page), .previous(page)]
                    journal.start()
                    let task = Task { await player.load(actions[which], source: key, displayed: page.id) }
                    try await waitUntil { channel.requestCount == 5 }
                    let notify = channel.stagePageFailure(changed: end == .change, delayed: delayed)
                    precondition((notify != nil) == delayed)
                    switch end {
                    case .cancellation: task.cancel()
                    case .retirement: channel.cancel()
                    case .change: channel.release.signal()
                    }
                    await task.value
                    notify?()
                    await Task.yield()
                    let report = journal.snapshot()!
                    let rows = report.records
                    let expected: PlaybackResult = end == .cancellation ? .cancelled : .failed
                    precondition(!channel.active && !player.connected && !report.jsonLines().contains("Secret query"))
                    precondition(Set(rows.map(\.op)).count == 1)
                    precondition(rows.filter { $0.stage == .catalog }.map(\.result) == [.pending, expected])
                    precondition(rows.filter { $0.stage == .publication }.count == (end == .change ? 1 : 0))
                    if end == .cancellation { precondition(rows.count == 2) }
                }
            }
        }
        print("PASS catalog cancellation, retirement and confirmed changes across notification orders")
    }

    private static func selectionEvents() async throws {
        let journal = PlaybackJournal.shared
        defer { journal.disable() }
        enum Scenario: CaseIterable {
            case finish, cancelPage, cancelRevisit, retire, changed, replace, clearPage, clearRevisit, late, off
        }
        for scenario in Scenario.allCases {
            journal.disable()
            let channel = try StreamScript(19, holdPage: true, revisit: true, changeRevisit: scenario == .changed)
            let output = StreamOutput()
            let player = ListenerPlayer(output: output)
            await player.connect(channel, label: "Private Marker")
            let page = player.page!, key = player.generation
            if scenario != .off && scenario != .late { journal.start() }
            let task = Task { await player.load(.next(page), source: key, displayed: page.id) }
            try await waitUntil { channel.requestCount == 4 }
            var admitted = 0
            await player.chooseVisible(page.rows[0].id, source: UUID()) { admitted += 1 }
            for index in [0, 6] {
                await player.chooseVisible(page.rows[index].id, source: key) { admitted += 1 }
            }
            precondition(admitted == 2 && output.starts.isEmpty)
            if let report = journal.snapshot() {
                let taps = report.records.filter { $0.stage == .selection }
                precondition(taps.count == 2 && taps[0].op != taps[1].op)
                let first = report.records.filter { $0.op == taps[0].op }
                precondition(first.map(\.stage) == [.selection, .pageWait, .pageWait])
                precondition(first.map(\.result) == [.ok, .pending, .cancelled])
                precondition(report.records.last?.stage == .pageWait && report.records.last?.result == .pending)
            }
            if scenario == .cancelPage {
                task.cancel()
            } else {
                if scenario == .finish { try await Task.sleep(for: .milliseconds(12)) }
                if scenario == .clearPage { journal.clear() }
                if scenario == .late { journal.start() }
                channel.release.signal()
                try await waitUntil { channel.requestCount == 5 }
                // The current revisit cannot be replaced or counted as another tap.
                await player.chooseVisible(page.rows[1].id, source: key) { admitted += 1 }
                precondition(admitted == 2 && output.starts.isEmpty)
                switch scenario {
                case .cancelRevisit: task.cancel()
                case .retire: channel.cancel()
                case .replace: await player.connect(try StreamScript(20), label: "Replacement")
                default:
                    if scenario == .finish { try await Task.sleep(for: .milliseconds(12)) }
                    if scenario == .clearRevisit { journal.clear() }
                    channel.release.signal()
                }
            }
            await task.value
            defer { player.stop() }
            guard let report = journal.snapshot() else {
                precondition(scenario == .off && output.starts == [0])
                continue
            }
            let records = report.records.filter { $0.stage != .catalog }
            let text = report.jsonLines()
            precondition(!text.contains("Private Marker") && !text.contains(page.rows[6].id.uuidString))
            precondition(!text.contains("Different album"))
            let changes = records.filter { $0.stage == .publication }
            precondition(changes.count == (scenario == .changed ? 1 : 0))
            switch scenario {
            case .cancelPage, .cancelRevisit, .replace, .retire, .changed:
                let stage: PlaybackStage = scenario == .cancelPage ? .pageWait : .revisit
                let failure = scenario == .retire || scenario == .changed
                let selected = records.last { $0.stage == .selection }!
                let terminal = records.last { $0.stage == stage && $0.op == selected.op }
                precondition(terminal?.result == (failure ? .failed : .cancelled) && output.starts.isEmpty)
                precondition(records.contains { $0.result.failed } == failure)
                if scenario == .changed {
                    precondition(changes[0].op == selected.op && changes[0].result == .unavailable)
                }
                precondition(!records.contains { $0.stage == .play })
            default:
                precondition(output.starts == [0] && channel.offsets == [0] && channel.requestCount == 7)
                let start = records.last!
                let rows = records.filter { $0.op == start.op }
                precondition(start.stage == .start && rows.filter { $0.stage == .play }.count == 1)
                let prior = rows.prefix { $0.stage != .play }
                if scenario == .finish {
                    precondition(prior.map(\.stage) == [.selection, .pageWait, .pageWait, .revisit, .revisit])
                    precondition(prior.map(\.result) == [.ok, .pending, .ok, .pending, .ok])
                    precondition(rows[2].elapsed(from: rows[1].time) >= 12 && rows[4].elapsed(from: rows[3].time) >= 12)
                    precondition(records.count == rows.count + 3)
                } else {
                    precondition(prior.map(\.stage) == (scenario == .clearRevisit ? [] : [.revisit, .revisit]))
                    precondition(rows.count == records.count && rows.allSatisfy { $0.duration == nil })
                }
            }
        }
        print("PASS selection waits, replacement, cancellation, retirement and fresh capture")
    }

    private static func selectionCancellation() async throws {
        // A task cancelled before admission must leave the page usable.
        let output = StreamOutput()
        let player = ListenerPlayer(output: output)
        let initial = try StreamScript(8)
        await player.connect(initial, label: "First")
        let row = player.rows[0]
        let cancelled = Task { await player.select(row) }
        cancelled.cancel()
        await cancelled.value
        precondition(initial.requestCount == 3 && initial.active && player.phase == .results)
        precondition(player.rows.first?.id == row.id && output.starts.isEmpty)

        let journal = PlaybackJournal.shared
        journal.start()
        defer { journal.disable() }
        enum Action: CaseIterable { case cancel, stop, replace }
        for detail in [true, false] {
            for action in Action.allCases {
                let channel = try StreamScript(9, hold: detail ? nil : 1,
                                               holdDetail: detail, delayRetiredReply: action == .replace)
                await player.connect(channel, label: "Original")
                let selected = player.rows[0]
                let key = player.generation
                let starts = output.starts.count
                journal.clear()
                let pending = Task { await player.select(selected) }
                let requests = detail ? 4 : 5
                try await waitUntil { channel.requestCount == requests }
                precondition(player.phase == .preparing && player.rows.isEmpty)
                switch action {
                case .cancel:
                    pending.cancel()
                    // The channel must be cancelled before the transport's
                    // own timeout. Only cancel can release this exchange.
                    try await waitUntil { !channel.active }
                case .stop:
                    player.stop()
                case .replace:
                    // The old response is already on its way. Hold it until
                    // the same copy on a different server is playing.
                    let replacement = try StreamScript(10)
                    await player.connect(replacement, label: "Replacement")
                    await player.select(player.rows[0])
                    pending.cancel()
                    channel.release.signal()
                }
                await pending.value
                let rows = journal.snapshot()!.records.filter { $0.op == 1 }
                let cancelledStage: PlaybackStage = detail ? .prepare : .probe
                precondition(rows.suffix(2).map(\.stage) == [cancelledStage, .end])
                precondition(rows.suffix(2).allSatisfy { $0.result == .cancelled })
                precondition(!rows.contains { $0.result.failed })
                precondition(!channel.active && channel.requestCount == requests && player.generation != key)
                if action == .replace {
                    precondition(player.stream?.recording.active == true && player.phase == .playing)
                    precondition(player.label == "Replacement" && output.starts.count == starts + 1)
                } else {
                    precondition(player.phase == (action == .cancel ? .failed : .stopped))
                    precondition(!player.connected && player.stream == nil && output.starts.count == starts)
                }
            }
        }

        let truncated = try StreamScript(11, fail: 1)
        await player.connect(truncated, label: "Incomplete")
        journal.clear()
        let starts = output.starts.count
        await player.select(player.rows[0])
        precondition(!truncated.active && player.phase == .failed && output.starts.count == starts)
        precondition(truncated.requestCount == 5 && truncated.offsets == [0])
        let failure = journal.snapshot()!.records
        precondition(failure.last?.stage == .end && failure.last?.result == .failed)
        precondition(!failure.contains { $0.result == .cancelled })
        let fresh = try StreamScript(12)
        await player.connect(fresh, label: "Fresh")
        await player.select(player.rows[0])
        precondition(player.phase == .playing && fresh.active && output.starts.count == starts + 1)
        player.stop()
        print("PASS cancelled selection, detail and first range, stop, delayed replacement and fresh selection")
    }

    private static func flacBlocks() async throws {
        var layout = mpx_flac_layout()
        layout.channels = 2
        layout.bits = 24
        layout.rate = 8000
        layout.frames = 0
        do { _ = try Format(flac: layout); preconditionFailure() } catch LocalError.format { }
        layout.frames = 1 << 36
        do { _ = try Format(flac: layout); preconditionFailure() } catch LocalError.format { }
        layout.frames = 1703
        let format = try Format(flac: layout)
        let blocks = FlacBlocks()
        let first = blocks.attempt
        let source = (0..<(1703 * 6)).map { UInt8(truncatingIfNeeded: $0) }
        let produce: @Sendable (FlacBlocks.Sink) -> Bool = { sink in
            source.withUnsafeBufferPointer { bytes in
                // Start halfway through a source callback, then split across
                // a 100 ms block and issue a short final block.
                sink.write(frame: 100, bytes: bytes.baseAddress! + 600, count: 797) &&
                    sink.write(frame: 897, bytes: bytes.baseAddress! + 5382, count: 806)
            }
        }
        var combined = [UInt8]()
        for frame: UInt64 in [100, 900, 1700] {
            let chunk = try await blocks.read(format, frame: frame, attempt: first,
                                              failed: { preconditionFailure() }, decode: produce)
            precondition(chunk.count == (frame == 1700 ? 18 : 4800))
            combined += chunk
        }
        precondition(combined.elementsEqual(source.dropFirst(600)))
        blocks.invalidate()

        // Hold the final data until the decoder accepts EOF, including
        // when the final quantum is exactly 100 ms.
        for mode in 0...3 {
            let attempt = blocks.attempt
            let failed = DispatchSemaphore(value: 0)
            do {
                _ = try await blocks.read(format, frame: 903, attempt: attempt, failed: { failed.signal() }) { sink in
                    source.withUnsafeBufferPointer { bytes in
                        switch mode {
                        case 0: return sink.write(frame: 904, bytes: bytes.baseAddress!, count: 799)
                        case 1: return sink.write(frame: 903, bytes: bytes.baseAddress!, count: 801)
                        case 2: return sink.write(frame: 903, bytes: bytes.baseAddress!, count: 799)
                        default:
                            precondition(sink.write(frame: 903, bytes: bytes.baseAddress!, count: 800))
                            return false
                        }
                    }
                }
                preconditionFailure("Released invalid final block")
            } catch is CancellationError { }
            try await waitUntil { failed.wait(timeout: .now()) == .success }
        }

        // Simulate one blocked range. A burst of seeks must replace the
        // pending decode without running obsolete work or retiring the grant.
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let key = blocks.attempt
        let pending = Task {
            try await blocks.read(format, frame: 0, attempt: key, failed: { preconditionFailure() }) { sink in
                entered.signal()
                precondition(resume.wait(timeout: .now() + 5) == .success)
                return produce(sink)
            }
        }
        try await waitUntil { entered.wait(timeout: .now()) == .success }
        blocks.invalidate()
        do { _ = try await pending.value; preconditionFailure() } catch is CancellationError { }
        for _ in 1...100 {
            let stale = blocks.attempt
            let cancelled = Task {
                try await blocks.read(format, frame: 1, attempt: stale,
                                      failed: { preconditionFailure() }) { _ in preconditionFailure() }
            }
            await Task.yield()
            blocks.invalidate()
            do { _ = try await cancelled.value; preconditionFailure() } catch is CancellationError { }
        }
        resume.signal()
        let current = blocks.attempt
        let prefix = try await blocks.read(format, frame: 100, attempt: current,
                                          failed: { preconditionFailure() }, decode: produce)
        precondition(prefix.elementsEqual(source[600..<5400]))
        // Cancel without demanding the pending second block. Confirm that the
        // suspended producer was released by starting a new tail-only decode.
        blocks.invalidate()
        let last = try await blocks.read(format, frame: 1702, attempt: blocks.attempt,
                                         failed: { preconditionFailure() }) { sink in
            source.withUnsafeBufferPointer { sink.write(frame: 1702, bytes: $0.baseAddress!, count: 1) }
        }
        precondition(last.elementsEqual(source.prefix(6)))
        print("PASS FLAC block framing, terminal EOF, cancellation, 100 seeks and fresh tail")
    }

    private static func silentBlock(_ decoder: Decoder) async throws -> Int {
        let block = try await decoder.next()
        let count = Int(block.frameLength)
        precondition(block.format.channelCount == 2 && block.format.sampleRate == 44100)
        for channel in 0...1 {
            let plane = UnsafeBufferPointer(start: block.floatChannelData![channel], count: count)
            precondition(plane.allSatisfy { $0 == 0 })
        }
        return count
    }

    // A separate host trial. Decode both channels through the real Rust
    // reader without opening a device. The sink can be deliberately stalled.
    static func diagnosticsWorkload(_ mode: String) async throws {
        precondition(["off", "local", "live", "blocked"].contains(mode))
        let journal = PlaybackJournal.shared
        let sharing = mode == "live" || mode == "blocked"
        var fds = [Int32](repeating: -1, count: 2)
        if sharing {
            precondition(Darwin.pipe(&fds) == 0)
            precondition(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0)
            journal.live.prepare(["--diagnostics-fd=\(fds[1])"])
        }
        defer {
            journal.disable()
            if sharing { close(fds[0]) }
        }
        if mode != "off" { journal.start() }
        if sharing { journal.grantLive() }
        if mode == "blocked" {
            // Start with a full test pipe regardless of host capacity. This
            // padding stays in the abandoned pipe, never in a real report.
            precondition(fcntl(fds[1], F_GETFL) & O_NONBLOCK != 0)
            let pad = [UInt8](repeating: 32, count: 512)
            for _ in 0..<4096 {
                if write(fds[1], pad, pad.count) == -1 { break }
            }
            precondition(write(fds[1], pad, pad.count) == -1 && errno == EAGAIN)
        }
        let start = ContinuousClock.now
        let cpu = clock()
        var total = 0, events = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        for cycle in 0..<32 {
            let source = try StreamScript(1)
            let output = StreamOutput()
            let player = ListenerPlayer(output: output)
            defer { player.stop() }
            await player.connect(source, label: "Synthetic")
            let before = ContinuousClock.now
            await player.select(player.rows[0])
            guard let stream = player.stream else { throw LocalError.file }
            let decoder = Decoder(stream: stream, start: 0)
            let first = try await silentBlock(decoder)
            let delay = before.duration(to: .now).components
            total += first
            for _ in 1..<40 { total += try await silentBlock(decoder) }
            player.pause()
            precondition(player.phase == .paused && output.starts.count == 1)
            if mode == "live" {
                let n = read(fds[0], &buffer, buffer.count)
                precondition(n > 0)
                events += buffer.prefix(n).filter { $0 == 10 }.count
            }
            var usage = rusage()
            precondition(getrusage(RUSAGE_SELF, &usage) == 0)
            let us = delay.seconds * 1_000_000 + delay.attoseconds / 1_000_000_000_000
            print(mode, "sample", cycle, us, usage.ru_maxrss)
            try await Task.sleep(until: start + .milliseconds(500 * (cycle + 1)), clock: .continuous)
        }
        let elapsed = start.duration(to: .now).components
        let cpuUS = Double(clock() - cpu) * 1_000_000 / Double(CLOCKS_PER_SEC)
        precondition(total == 32 * 176_400 && (journal.snapshot() != nil) == (mode != "off"))
        if sharing { precondition(journal.live.state == .sharing) }
        if mode == "live" { precondition(events > 0 && journal.live.dropped == 0) }
        if mode == "blocked" { precondition(journal.live.dropped > 0) }
        print(mode, "complete", total, elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000,
              Int(cpuUS), events, journal.live.dropped)
    }

    // A WAV decoder may fetch its initial queue in one validated range.
    // Only the consumer of that exact attempt may use the remaining PCM.
    private static func waveStart() async throws {
        for scenario in 0...3 {
            let source = try StreamScript(30 + UInt64(scenario), fail: scenario == 3 ? 2 : nil)
            defer { source.cancel() }
            let player = ListenerPlayer(output: StreamOutput())
            await player.connect(source, label: "Library")
            await player.select(player.rows[0])
            guard let stream = player.stream else { throw LocalError.file }
            let decoder = Decoder(stream: stream, start: 0)
            if scenario == 3 {
                do { _ = try await decoder.next(); preconditionFailure("Partial startup range accepted") } catch {}
                precondition(!source.active && source.offsets == [0, 44])
                continue
            }
            let first = try await silentBlock(decoder)
            precondition(first == 4410 && source.offsets == [0, 44])
            if scenario == 0 {
                for _ in 1..<4 {
                    let size = try await silentBlock(decoder)
                    precondition(size == 4410 && source.offsets == [0, 44])
                }
                let next = try await silentBlock(decoder)
                precondition(next == 4410 && source.offsets == [0, 44, 70604])
                continue
            }
            if scenario == 1 { stream.recording.cancelPending() } else { source.cancel() }
            do { _ = try await decoder.next(); preconditionFailure("Retired startup buffer accepted") } catch {}
            precondition(source.offsets == [0, 44])
            if scenario == 1 {
                let tail = Decoder(stream: stream, start: 176400 - 4413)
                let whole = try await silentBlock(tail)
                let partial = try await silentBlock(tail)
                precondition(whole == 4410 && partial == 3 && source.offsets == [0, 44, 687992])
            }
        }
        print("WAV first fill, single refill, short tail, bad range, seek and retirement passed.")
    }

    private static func waveReadAhead() async throws {
        enum Case: CaseIterable { case full, short, seek, withdraw, pending, broken }
        for (index, test) in Case.allCases.enumerated() {
            let source = try StreamScript(60 + UInt64(index), hold: test == .pending ? 3 : nil,
                                          fail: test == .broken ? 3 : nil)
            defer { source.cancel() }
            let player = ListenerPlayer(output: StreamOutput())
            await player.connect(source, label: "Library")
            await player.select(player.rows[0])
            guard let stream = player.stream else { throw LocalError.file }
            let start: UInt64 = test == .short ? 176400 - 4 * 4410 - 3 : 0
            let decoder = Decoder(stream: stream, start: start)
            for _ in 0..<4 {
                let size = try await silentBlock(decoder)
                precondition(size == 4410)
            }
            let first = 44 + 4 * start
            let ranges: [UInt64] = [0, first, first + 70560]
            if test == .pending {
                let pending = Task { try await decoder.readAhead() }
                try await waitUntil { source.offsets == ranges }
                do { _ = try await decoder.next(); preconditionFailure("Concurrent read") }
                catch is CancellationError {}
                stream.recording.cancelPending()
                source.release.signal()
                do { try await pending.value; preconditionFailure("Accepted obsolete reply") }
                catch is CancellationError {}
                precondition(source.active && source.offsets == ranges)
                continue
            }
            if test == .broken {
                do { try await decoder.readAhead(); preconditionFailure("Accepted truncated reply") } catch {}
                precondition(!source.active && source.offsets == ranges)
                continue
            }
            try await decoder.readAhead()
            precondition(source.offsets == ranges)
            if test == .seek || test == .withdraw {
                if test == .seek { stream.recording.cancelPending() } else { source.cancel() }
                do { _ = try await decoder.next(); preconditionFailure("Consumed retired range") }
                catch is CancellationError {}
                precondition(source.offsets == ranges)
                continue
            }
            for _ in 0..<(test == .short ? 1 : 4) {
                try await decoder.readAhead()
                let count = try await silentBlock(decoder)
                precondition(count == (test == .short ? 3 : 4410) && source.offsets == ranges)
            }
            try await decoder.readAhead()
            precondition(source.offsets == (test == .short ? ranges : ranges + [first + 141120]))
        }
        print("WAV read-ahead retained one range, rejected stale and broken replies, and clipped at EOF.")
    }

    // Exercise the real MPX1 reader, FLAC decoder and planar conversion.
    // StreamOutput observes retirement only. No output hardware is involved.
    private static func progressiveFlac() async throws {
        for bits in [16, 24] {
            // Five complete FLAC blocks fit in three or four ranges. Hold
            // the next range needed by the fifth 100 ms PCM buffer. The
            // first exchange was a separate metadata probe at offset zero.
            let held = bits == 16 ? 5 : 6
            for malformed in [false, true] {
                let channel = try StreamScript(10, hold: held, fail: malformed ? held : nil,
                                               flac: bits, longFlac: true)
                let output = StreamOutput()
                let player = ListenerPlayer(output: output)
                await player.connect(channel, label: "Synthetic")
                await player.select(player.rows[0])
                guard let stream = player.stream else { throw LocalError.format }
                precondition(stream.format.frames == 49152 && stream.format.bits == bits)
                let size = bits == 16 ? 196770 : 295074
                precondition(stream.recording.bytes == size)
                let offsets = [UInt64(0)] + stride(from: 0, to: size, by: 32768).map { UInt64($0) }
                let decoder = Decoder(stream: stream, start: 0)
                var delivered = 0
                for _ in 0..<4 {
                    let count = try await silentBlock(decoder)
                    precondition(count == 4410)
                    delivered += count
                }
                let pending = Task { try await silentBlock(decoder) }
                try await waitUntil { channel.offsets.count == held }
                precondition(held < offsets.count && channel.offsets.elementsEqual(offsets.prefix(held)))
                precondition(delivered == 17640 && channel.active)
                channel.release.signal()
                if malformed {
                    do { _ = try await pending.value; preconditionFailure("Accepted incomplete MPX1 trailer") }
                    catch { }
                    try await waitUntil { player.phase == .failed }
                    precondition(!channel.active && channel.offsets.count == held && output.stops == 1)
                    precondition(!player.connected && player.stream == nil)
                } else {
                    let fifth = try await pending.value
                    precondition(fifth == 4410)
                    delivered += fifth
                    while delivered < 49152 {
                        let count = try await silentBlock(decoder)
                        precondition(count == min(4410, 49152 - delivered))
                        delivered += count
                    }
                    precondition(delivered == 49152 && channel.active && channel.offsets == offsets)
                }
                player.stop()
            }
        }
        print("PASS progressive FLAC 16/24, four PCM buffers before tail, full decode and malformed-range retirement")
    }

    private static func embeddedFront() async throws {
        func word(_ n: Int) -> Data {
            withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
        }
        for (type, mime) in [("public.png", "image/png"), ("public.jpeg", "image/jpeg")] {
            let file = NSMutableData()
            guard let bitmap = CGContext(data: nil, width: 768, height: 384, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let dest = CGImageDestinationCreateWithData(file, type as CFString, 1, nil)
                else { throw LocalError.file }
            bitmap.setFillColor(red: 0.85, green: 0.23, blue: 0.1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: 768, height: 384))
            guard let image = bitmap.makeImage() else { throw LocalError.file }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw LocalError.file }
            let encoded = file as Data
            let display = await FrontDecoder.shared.decode(encoded)
            precondition(display?.width == 512 && display?.height == 256)
            let slice = (Data([0]) + encoded).dropFirst()
            precondition(ListenerArtwork.decode(slice) == nil)
            let corrupt = Data(encoded.dropLast(8))
            precondition(ListenerArtwork.decode(corrupt) == nil)
            precondition(ListenerArtwork.decode(Data(count: 2_097_153)) == nil)
            guard mpx_stream_flac_available() else { continue }
            for input in [encoded, corrupt] {
                var body = word(3) + word(mime.utf8.count) + Data(mime.utf8)
                for n in [0, 768, 384, 24, 0, input.count] { body.append(word(n)) }
                body.append(input)
                let block = word(0x86000000 | body.count) + body
                let channel = try StreamScript(7, flac: 16, picture: block)
                let player = ListenerPlayer(output: StreamOutput())
                await player.connect(channel, label: "Synthetic")
                precondition(channel.offsets.isEmpty)
                await player.select(player.rows[0])
                guard let stream = player.stream else { throw LocalError.file }
                if input == encoded { precondition(stream.front == encoded) }
                else { precondition(stream.front.flatMap(ListenerArtwork.decode) == nil) }
                let packet = try await Decoder(stream: stream, start: 0).next()
                precondition(packet.frameLength == 4096 && channel.offsets == [0, 0])
                player.stop()
                precondition(!stream.recording.active && player.stream == nil)
            }
        }
    }

    private static func flacIntegration() async throws {
        try await embeddedFront()
        for bits in [16, 24] {
            for truncated in [false, true] {
                let channel = try StreamScript(7, flac: bits, truncated: truncated)
                let player = ListenerPlayer(output: StreamOutput())
                await player.connect(channel, label: "Synthetic")
                let row = player.rows[0]
                await player.select(row)
                if !mpx_stream_flac_available() {
                    precondition(!row.playable && player.phase == .results && channel.requestCount == 3)
                    player.stop()
                    continue
                }
                guard let stream = player.stream else { throw LocalError.format }
                precondition(stream.format.frames == 4096 && stream.format.bits == bits)
                let decoder = Decoder(stream: stream, start: 0)
                if truncated {
                    do { _ = try await decoder.next(); preconditionFailure("Truncated FLAC accepted") } catch { }
                    try await waitUntil { player.phase == .failed }
                    precondition(!channel.active)
                } else {
                    let block = try await decoder.next()
                    precondition(block.frameLength == 4096)
                    for channel in 0...1 {
                        let plane = UnsafeBufferPointer(start: block.floatChannelData![channel], count: 4096)
                        precondition(plane.allSatisfy { $0 == 0 })
                    }
                    player.pause()
                    player.seek(stream.format.lastFrameSeconds, selection: row.id)
                    player.play()
                    let last = try await Decoder(stream: stream, start: 4095).next()
                    precondition(last.frameLength == 1 && last.floatChannelData![1][0] == 0)
                    precondition(channel.offsets == [0, 0, 0])
                }
                player.stop()
            }
        }
        if mpx_stream_flac_available() {
            try await progressiveFlac()
            for malformed in [false, true] {
                let channel = try StreamScript(9, hold: 2, fail: malformed ? 2 : nil, flac: 16)
                let player = ListenerPlayer(output: StreamOutput())
                await player.connect(channel, label: "Replacement")
                await player.select(player.rows[0])
                guard let stream = player.stream else { throw LocalError.format }
                let decode = Decoder(stream: stream, start: 0)
                let pending = Task { try await decode.next().frameLength }
                try await waitUntil { channel.offsets.count == 2 }
                player.pause()
                let fresh = Decoder(stream: stream, start: 4095)
                channel.release.signal()
                do { _ = try await pending.value; preconditionFailure("Stale output") } catch { }
                if malformed {
                    do { _ = try await fresh.next(); preconditionFailure("Reused failed channel") } catch { }
                    try await waitUntil { player.phase == .failed }
                    precondition(!channel.active && channel.offsets.count == 2)
                } else {
                    let last = try await fresh.next()
                    precondition(last.frameLength == 1 && channel.active && channel.offsets.count == 3)
                }
                player.stop()
            }
        }
        print(mpx_stream_flac_available() ? "PASS synthetic FLAC decode, seek and truncation" :
                  "PASS unavailable FLAC refused before preparation")
    }

    private static func previewFiles(_ root: URL, valid: Data) async throws {
        let file = root.appendingPathComponent("Boundary.flac")
        let link = root.appendingPathComponent("Link.flac")
        let wrong = root.appendingPathComponent("Wrong.wav")
        try valid.write(to: file)
        try valid.write(to: wrong)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for url in [link, wrong] {
            do { _ = try await LocalFLAC.open(url); preconditionFailure("Opened wrong file") }
            catch LocalError.file { }
        }
        try Data().write(to: file)
        do { _ = try await LocalFLAC.open(file); preconditionFailure("Opened empty file") }
        catch LocalError.size { }
        try Data(repeating: 0, count: valid.count).write(to: file)
        do { _ = try await LocalFLAC.open(file); preconditionFailure("Opened malformed header") }
        catch LocalError.format { }

        // This frame is shorter than one output quantum. A truncated CRC
        // or trailing bytes must withhold all of it, even after a valid probe.
        let limit = UInt64(32 * 1024 * 1024)
        for length in [UInt64(valid.count - 1), limit, limit + 1] {
            try valid.write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: length)
            try handle.close()
            if length > limit {
                do { _ = try await LocalFLAC.open(file); preconditionFailure("Opened oversized file") }
                catch LocalError.size { }
                continue
            }
            let source = try await LocalFLAC.open(file)
            let key = source.attempt
            precondition(source.format.frames == 4096)
            do {
                _ = try await Decoder(preview: source, start: 0).next()
                preconditionFailure("Released invalid FLAC tail")
            } catch is CancellationError { }
            precondition(source.attempt != key)
        }
    }

    private static func previewPlayback(_ player: PreviewPlayer, _ output: PreviewProbe,
                                        _ file: URL, bits: Int) async throws {
        guard let format = player.format else { throw LocalError.format }
        precondition(format.frames == 49152 && format.bits == bits && player.phase == .paused)
        precondition(player.title == file.lastPathComponent && player.position == 0 && output.starts.isEmpty)
        // Replacement after opening cannot change this immutable selection.
        try Data([0]).write(to: file)
        player.play()
        guard let selected = output.source else { throw LocalError.output }
        precondition(player.phase == .buffering && output.starts == [0])
        output.callbacks[0](.started("Synthetic"))
        let original = Decoder(preview: selected, start: 0)
        let first = try await silentBlock(original)
        precondition(first == 4410)
        output.position = 24256.0 / 44100
        player.pause()
        precondition(player.phase == .paused && format.startFrame(at: player.position) == 24256)
        do { _ = try await original.next(); preconditionFailure("Decoded across pause") }
        catch is CancellationError { }
        player.play()
        precondition(format.startFrame(at: output.starts[1]) == 24256)
        output.callbacks[1](.started("Synthetic"))
        player.seek(.nan)
        precondition(output.starts.count == 2 && player.phase == .playing)
        player.seek(10)
        output.callbacks[0](.ended)
        output.callbacks[1](.failed)
        precondition(player.phase == .buffering && output.starts.count == 3 && output.discards == [false, false])
        let frame = format.startFrame(at: output.starts[2])
        precondition(frame == 49151 && output.source === selected)
        output.callbacks[2](.started("Synthetic"))
        let tail = try await silentBlock(Decoder(preview: selected, start: frame))
        precondition(tail == 1)
        output.stop(discardGraph: false)
        output.callbacks[2](.ended)
        precondition(player.phase == .ended && player.position == format.seconds)
        player.seek(-10)
        precondition(player.phase == .paused && player.position == 0 && output.starts.count == 3)
        player.play()
        player.receive(.interruptionEnded)
        precondition(output.starts.last == 0 && player.phase == .buffering)
        if bits == 16 {
            player.receive(.servicesLost)
            precondition(output.discards.last == true)
        } else {
            output.callbacks[3](.started("Synthetic"))
            output.onStop = { player.receive(.unplugged) }
            player.seek(0.5)
            precondition(output.discards.last == false)
        }
        output.callbacks[3](.started("Late"))
        player.play()
        precondition(player.phase == .failed && player.format == nil && player.failure != nil)
        precondition(output.starts.count == 4 && output.source == nil)
    }

    private static func localPreview() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = Library(folder: root.appendingPathComponent("Shelf"))
        try manager.createDirectory(at: library.folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let wav = root.appendingPathComponent("Local.wav")
        try StreamScript(1).media.write(to: wav)
        let track = try library.copy(wav, available: Library.quota)
        let saved = Snapshot(version: 1, tracks: [track], order: [1, 1], index: 1, position: 0.25)
        try Library.Writer(library).save(saved)
        let shelf = try await Player.open(library, output: PreviewProbe())
        let original = try Data(contentsOf: library.state)
        let inventory = try manager.contentsOfDirectory(atPath: library.folder.path).sorted()
        let selected = shelf.entries[1]
        precondition(shelf.current == selected && shelf.snapshot == saved && shelf.phase == .paused)
        let file = root.appendingPathComponent("Sample.FLAC")
        for bits in [16, 24] {
            try StreamScript(2, flac: bits, longFlac: true).media.write(to: file)
            let output = PreviewProbe()
            guard let player = PreviewPlayer(shelf, output: output) else { throw LocalError.busy }
            precondition(PreviewPlayer(shelf, output: output) == nil && !shelf.canChangeQueue)
            let command = ContinuousClock.now
            shelf.apply(.play, receivedAt: command)
            shelf.seek(0)
            shelf.next()
            shelf.enqueue(track, play: true)
            await player.open(file)
            if mpx_stream_flac_available() {
                try await previewPlayback(player, output, file, bits: bits)
            } else {
                player.play()
                precondition(player.phase == .failed && player.format == nil && output.starts.isEmpty)
                do { _ = try await LocalFLAC.open(file); preconditionFailure("Decoder not linked") }
                catch LocalError.format { }
            }
            player.end()
            shelf.apply(.play, receivedAt: command)
            precondition(shelf.current == selected && shelf.snapshot == saved && shelf.canChangeQueue)
            precondition(player.phase == .closed && player.title.isEmpty)
        }
        if mpx_stream_flac_available() {
            let valid = try StreamScript(3, flac: 16).media
            try await previewFiles(root, valid: valid)
            try valid.write(to: file)
            // Retire the standalone preview synchronously, before the open task
            // can use the audio system. Its old token must never reattach.
            let graph = Output()
            let journal = PlaybackJournal.shared
            graph.play(preview: try await LocalFLAC.open(file), seconds: 0) { _ in preconditionFailure("Retired preview callback") }
            journal.start(inProgress: true)
            precondition(graph.attempt != nil)
            graph.attachCapture(for: UUID()) { preconditionFailure("Attached a stale preview token") }
            graph.stop()
            journal.start(inProgress: true)
            precondition(graph.attempt == nil && journal.snapshot()!.records.isEmpty)
            journal.disable()
            let output = PreviewProbe()
            guard let player = PreviewPlayer(shelf, output: output) else { throw LocalError.busy }
            await player.open(file)
            player.play()
            player.end()
            guard let fresh = PreviewPlayer(shelf, output: output) else { throw LocalError.busy }
            player.end()
            output.callbacks[0](.started("Late"))
            output.callbacks[0](.failed)
            precondition(player.phase == .closed && output.discards == [false] && shelf.visitingListener)
            let cancelled = Task { await fresh.open(file) }
            cancelled.cancel()
            await cancelled.value
            precondition(fresh.phase == .failed && fresh.format == nil && output.starts == [0])
            fresh.end()
        }
        let after = try Data(contentsOf: library.state)
        let files = try manager.contentsOfDirectory(atPath: library.folder.path).sorted()
        precondition(original == after && files == inventory && shelf.snapshot == saved)
        precondition(shelf.current == selected && shelf.phase == .paused && shelf.canChangeQueue)
        print(mpx_stream_flac_available() ? "PASS local FLAC preview, seek, cancellation, file limits and queue isolation" :
                  "PASS local FLAC preview unavailable, paused duplicate and shelf preserved")
    }

    private static func playlists(_ original: ListenerPage, _ updated: ListenerPage, _ other: ListenerPage?) {
        var book = VisitPlaylists()
        book.update(original, connected: true)
        precondition(book.matches(original))
        let list = VisitPlaylists.Playlist(name: "  Night train  ")
        book.save(list)
        precondition(book.lists.first?.name == "Night train")
        precondition(!book.accepts("night TRAIN") && !book.accepts("  ") && !book.accepts("a\u{202E}b"))
        precondition(!book.accepts(String(repeating: "a", count: 193)))
        let a = GalleryTrack(original.rows[6]), b = GalleryTrack(original.rows[7])
        let ids = [a, b, a, a].compactMap { book.add($0, to: list.id) }
        precondition(Set(ids).count == 4)
        book.playing = ids[2]
        book.selected = list.id
        book.update(nil, connected: true)
        precondition(!book.matches(nil))
        book.update(updated, connected: true)
        precondition(book.playing == ids[2] && book.selected == list.id && book.matches(updated))
        // A refreshed page invalidates every old selection. A different
        // sort and the repeated recording must leave the playlist intact.
        let rows = Dictionary(uniqueKeysWithValues: updated.rows.reversed().map { ($0.playlistKey, GalleryTrack($0)) })
        precondition(rows[a.key]?.id != a.id && rows[a.key]?.id == updated.rows[6].id)
        var finished = book
        finished.playing = ids[3]
        precondition(finished.neighbor(of: ids[3], forward: true, rows: rows) == nil)
        finished.endHandled = true
        let fifth = finished.add(b, to: list.id)
        let next = finished.neighbor(of: ids[3], forward: true, rows: rows)
        precondition(fifth != nil && next?.id == fifth && finished.playing == ids[3])
        precondition(!finished.continuing(.ended, hasNext: true))
        finished.endHandled = false
        precondition(finished.continuing(.ended, hasNext: true))
        precondition(!finished.continuing(.paused, hasNext: true))
        precondition(!finished.continuing(.ended, hasNext: false))
        for i in ids.indices {
            let next = book.neighbor(of: ids[i], forward: true, rows: rows)
            let previous = book.neighbor(of: ids[i], forward: false, rows: rows)
            precondition(next?.id == (i < 3 ? ids[i + 1] : nil))
            precondition(previous?.id == (i > 0 ? ids[i - 1] : nil))
        }
        precondition(book.neighbor(of: ids[0], forward: true, rows: rows.filter { $0.key != b.key })?.id == ids[2])
        precondition(book.neighbor(of: ids[1], forward: false, rows: [:]) == nil)
        var edited = book.lists[0]
        edited.name = "First light"
        edited.entries.swapAt(2, 0)
        book.save(edited)
        precondition(book.playing == ids[2] && book.neighbor(of: ids[2], forward: false, rows: rows) == nil)
        edited.entries.removeFirst()
        book.save(edited)
        precondition(book.playing == nil && book.lists[0].name == edited.name)
        if let other {
            var replaced = book
            replaced.playing = ids[0]
            replaced.update(other, connected: true)
            precondition(replaced.lists.isEmpty && replaced.selected == nil && replaced.playing == nil)
            precondition(replaced.matches(other) && !replaced.matches(updated))
        }
        var removed = book
        removed.remove(list.id)
        precondition(removed.lists.isEmpty && removed.selected == nil)
        book.update(nil, connected: false)
        precondition(book.lists.isEmpty && book.selected == nil && !book.matches(updated))
    }

    // Exercise an optional host after independent admission. Nothing here
    // registers identities, opens a connection or requests playback.
    private static func displayVisit(_ player: ListenerPlayer, _ page: ListenerPage,
                                     _ documents: [Data], _ version: String, _ pixel: Data) throws {
        typealias Gate = DisplayAgreement
        typealias Visit = LibraryDisplayVisit
        let shelf = ListenerShelf(player: player)
        let tracks = page.rows.prefix(2).map(GalleryTrack.init)
        let interest = Visit.Selection(source: player.generation, page: page.id, rows: tracks.map(\.id))
        let generation = "85a4d769d6fc5623af87cf7687220192d9e9d6732c228782ebe8def27e3d338b"
        let publication = String(repeating: "e", count: 64)
        func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
        func word(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func text(_ s: String) -> Data { Data(s.utf8) }

        let server = P256.Signing.PrivateKey().publicKey
        let device = P256.Signing.PrivateKey()
        let authorizer = P256.Signing.PrivateKey()
        let host = digest(server.derRepresentation)
        let peer = digest(device.publicKey.derRepresentation)
        let role = digest(authorizer.publicKey.derRepresentation)
        let policy = text("MPX/display/origin/1\0") + Data(count: 176) + text("two generated rows")
        var table = text("MPXT") + Data([1, 2, 0, 0])
        for id in [publication, generation, "demo"] { table += digest(text(id)) }
        table += digest(policy)
        let images = [pixel, Data()]
        for i in documents.indices {
            table += Data([UInt8(i), 1, 0, 0])
            table += text(String(format: "%032x", i + 1)) + text(version)
            table += digest(documents[i]) + digest(images[i])
        }
        let plan = Gate.Plan(mode: .full, library: "demo", publication: publication, generation: generation,
                             serverLeaf: host, deviceLeaf: peer, server: server, device: device.publicKey,
                             approver: authorizer.publicKey, policy: policy, template: table)
        enum Refusal { case none, device, operatorRole, channel, document }
        func admit(_ fault: Refusal = .none) throws -> (Gate, [Data]) {
            let token = text(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            let exporter = digest(token)
            let clock = ContinuousClock.now
            let now = Date()
            let epoch = UInt64(now.timeIntervalSince1970)
            let times = word(epoch) + word(epoch + 60)
            var approval = policy
            approval.replaceSubrange(21..<197, with: token + times + host + peer + role + exporter)
            var received = table
            received.replaceSubrange(104..<136, with: digest(approval))
            let input = text("MPXB") + token + times + host + peer + digest(received) + exporter
            let proof = try device.signature(for: text("MPX/display/device/1\0") + input).derRepresentation
            let consent = try authorizer.signature(for: text("MPX/display/operator/1\0") + input).derRepresentation
            let channel = Gate.Channel(serverLeaf: host, deviceLeaf: peer, server: server, device: device.publicKey,
                                       exporterHash: fault == .channel ? peer : exporter)
            let gate = Gate(plan: plan, authenticated: channel, anchor: now, started: clock)
            if fault == .document { received[236] ^= 1 }
            let end = gate.consume(binding: input, deviceProof: fault == .device ? consent : proof,
                                   operatorProof: fault == .operatorRole ? proof : consent, received: received)
            if fault != .none {
                precondition(end == nil && !gate.current())
                precondition(gate.consume(binding: input, deviceProof: proof, operatorProof: consent,
                                          received: received) == nil)
                return (gate, [])
            }
            precondition(end != nil && gate.current())
            var frames: [Data] = []
            for i in documents.indices {
                let bytes = documents[i].count
                var frame = text("MPXD") + Data([1, 1, UInt8(i), 2, 0, 0])
                frame += Data([UInt8(bytes >> 8), UInt8(truncatingIfNeeded: bytes), 0, UInt8(images[i].count), 0, 0])
                frames.append(frame + token + documents[i] + images[i])
            }
            return (gate, frames)
        }
        for error in [Refusal.device, .operatorRole, .channel, .document] { _ = try admit(error) }
        var retired = 0
        func start() throws -> (Gate, [Data]) {
            let (gate, frames) = try admit()
            precondition(gate.open(player: player, selection: interest, cancel: { retired += 1 }) != nil)
            return (gate, frames)
        }
        let (first, frames) = try start()
        precondition(!first.presentOrdinary(frames.reversed(), current: { true }))
        precondition(retired == 1 && shelf.display == nil)
        let (old, before) = try start()
        precondition(old.presentOrdinary(before, current: { true }))
        guard let display = shelf.display else { throw LocalError.format }
        precondition(display.entry(for: tracks[0], source: player.generation)?.image != nil)
        precondition(display.entry(for: tracks[1], source: player.generation)?.image == nil)
        precondition(display.entry(for: tracks[1], source: player.generation)?.title == "Second")
        let (replacement, after) = try start()
        precondition(retired == 2 && shelf.display == nil && !old.current())
        precondition(replacement.presentOrdinary(after, current: { true }))
        let stale = Visit.Selection(source: UUID(), page: page.id, rows: interest.rows)
        let (late, _) = try admit()
        precondition(late.open(player: player, selection: stale, cancel: { retired += 1 }) == nil)
        old.retire()
        precondition(retired == 3 && shelf.display != nil && replacement.current())
        replacement.retire()
        precondition(shelf.display == nil && retired == 4)
        let (interrupted, packets) = try start()
        precondition(!interrupted.presentOrdinary(packets) { interrupted.retire(); return true })
        precondition(shelf.display == nil && retired == 5)

        // The public projection never discloses the private source statement.
        // Separate generations, the display entry and the listening page must agree.
        let shown = String(repeating: "d", count: 64)
        let grant = digest(text("approved synthetic scope"))
        let proofHash = digest(text("static policy suffix"))
        let live = digest(text("live policy"))
        let enrolled = [1, 2].map { text(String(format: "%032x", $0)) + text(version) }
        let roster = text("MPXE") + Data([1, 0, 0, 2]) + enrolled[0] + enrolled[1]
        enum Denial { case none, missingNominee, binding, otherScope, wrongRoster, stale, changed, replay, bypass, second, wrongTable }
        final class Host { var online = true }
        let firstHost = Host()
        func picture(_ index: Int, _ edition: Data, _ fault: Denial = .none) throws -> Gate? {
            var doc = documents[0]
            if index == 1 {
                var row = try JSONSerialization.jsonObject(with: doc) as! [String: Any]
                row["track"] = String(format: "%032x", index + 1)
                doc = try JSONSerialization.data(withJSONObject: row)
            }
            var template = text("MPXT") + Data([1, 1, 0, 0])
            for s in [publication, shown, "demo"] { template += digest(text(s)) }
            template += proofHash + Data([0, 2, 0, 0]) + enrolled[index]
            template += digest(doc) + digest(pixel)
            let p = Gate.Plan(mode: .pictures, library: "demo", publication: publication, generation: shown,
                              serverLeaf: host, deviceLeaf: peer, server: server, device: device.publicKey,
                              approver: authorizer.publicKey, policy: proofHash, template: template)
            let token = text(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            let exporter = digest(token)
            let channel = Gate.Channel(serverLeaf: host, deviceLeaf: peer, server: server, device: device.publicKey,
                                       exporterHash: exporter)
            let tick = ContinuousClock.now
            let now = Date(), issued = UInt64(now.timeIntervalSince1970)
            let gate = Gate(projected: p, authenticated: channel, anchor: now, started: tick)
            var exact = template
            exact.replaceSubrange(104..<136, with: live)
            var input = text("MPXB") + token + word(issued) + word(issued + (fault == .stale ? 91 : 60))
            input += host + peer + digest(exact) + exporter
            if fault == .binding { input[179] ^= 1 }
            let bytes = gate.deviceRequest(binding: input, policyDigest: live)
            if fault == .binding || fault == .stale { precondition(bytes == nil); return nil }
            precondition(bytes == text("MPX/display/device/1\0") + input)
            if fault == .replay {
                precondition(gate.deviceRequest(binding: input, policyDigest: live) == nil)
                return nil
            }
            let signed = try device.signature(for: bytes!).derRepresentation
            let approved = try authorizer.signature(for: text("MPX/display/operator/1\0") + input).derRepresentation
            var scope = text("MPX/display/scope/1\0") + input + grant
            scope += digest(template) + digest(edition) + text(publication) + text(generation)
            let evidence = try authorizer.signature(for: scope).derRepresentation
            if fault != .bypass {
                let checked = gate.scopeProof(evidence, enrollmentHash: fault == .otherScope ? live : grant,
                                              edition: edition, listeningPublication: publication,
                                              listeningGeneration: generation)
                if fault == .otherScope { precondition(!checked); return nil }
                precondition(checked)
            }
            if fault == .wrongTable { exact[104] ^= 1 }
            let end = gate.consume(binding: input, deviceProof: signed, operatorProof: approved, received: exact)
            if fault == .bypass || fault == .wrongTable { precondition(end == nil); return nil }
            precondition(end != nil)
            guard let selected = Gate.projectedSelection(player: player, listeningGeneration: generation,
                                                        template: template) else { throw LocalError.format }
            precondition(selected.rows == [tracks[index].id])
            let valid = gate.resolveProjected(player: player, selection: selected,
                                              listeningGeneration: generation,
                                              edition: fault == .wrongRoster ? Data() : edition)
            if fault == .wrongRoster || fault == .missingNominee { precondition(!valid); return nil }
            precondition(valid)
            let opened = gate.open(player: player, selection: selected,
                                   live: { index != 0 || firstHost.online }, cancel: {})
            if fault == .second { precondition(opened == nil); return nil }
            precondition(opened != nil)
            var packet = text("MPXD") + Data([1, 1, 0, 1, 0, 0])
            packet += Data([UInt8(doc.count >> 8), UInt8(truncatingIfNeeded: doc.count), 0, 3, 0, 0])
            packet += token + doc + pixel
            if fault == .changed { packet[packet.count - 1] ^= 1 }
            let visible = gate.presentOrdinary([packet], current: { true })
            if fault == .changed { precondition(!visible); return nil }
            precondition(visible)
            return gate
        }
        for error in [Denial.binding, .otherScope, .wrongRoster, .stale, .changed, .replay, .bypass, .wrongTable] {
            _ = try picture(0, roster, error)
            precondition(player.projectedVisits.isEmpty)
        }
        let oldCopy = text(String(format: "%032x", 1)) + text(String(repeating: "0", count: 64))
        let staleRoster = text("MPXE") + Data([1, 0, 0, 2]) + oldCopy + enrolled[1]
        _ = try picture(0, staleRoster, .missingNominee)
        precondition(player.projectedVisits.isEmpty)
        // A signed release roster can cover a larger view than this page.
        // Never let another edition, or another version of its second row,
        // borrow the first picture just because the tile has two members.
        for sibling in [text(String(format: "%032x", 3)) + text(version),
                        text(String(format: "%032x", 2)) + text(String(repeating: "0", count: 64))] {
            let alternate = text("MPXE") + Data([1, 0, 0, 2]) + enrolled[0] + sibling
            guard let gate = try picture(0, alternate),
                  let item = player.projectedVisits[tracks[0].id] else { throw LocalError.format }
            precondition(item.projectedEntry(tracks[0])?.image != nil)
            precondition(item.projectedCover(tracks) == nil)
            gate.retire()
            precondition(player.projectedVisits.isEmpty)
        }
        let a = try picture(0, roster)
        let b = try picture(1, Data())
        let left = player.projectedVisits[tracks[0].id]
        let right = player.projectedVisits[tracks[1].id]
        precondition(left?.projectedCover(tracks) != nil && right?.projectedCover(tracks) == nil)
        precondition(right?.projectedEntry(tracks[1])?.image != nil && left?.projectedEntry(tracks[1]) == nil)
        precondition(left?.projectedCover([tracks[0], tracks[0]]) == nil)
        _ = try picture(0, roster, .second)
        precondition(left?.projectedCover(tracks) != nil)
        firstHost.online = false
        precondition(left?.projectedCover(tracks) == nil && right?.projectedEntry(tracks[1])?.image != nil)
        a?.retire()
        precondition(player.projectedVisits.count == 1 && left?.projectedCover(tracks) == nil)
        precondition(right?.projectedEntry(tracks[1])?.image != nil)
        b?.retire()
        precondition(player.projectedVisits.isEmpty)
    }

    static func approvedShelf() async throws {
        typealias Visit = ShelfAttachment.Request
        typealias Slot = ShelfAttachment.Handoff
        let source = try StreamScript(12, holdPage: true)
        let output = StreamOutput()
        let player = ListenerPlayer(output: output)
        let shelf = ListenerShelf(player: player)
        await player.connect(source, label: "Synthetic")
        guard let page = player.page else { throw LocalError.format }
        let rows = page.rows.prefix(2).map(GalleryTrack.init)
        let ids = rows.map(\.id)
        let key = player.generation
        precondition(shelf.display == nil)
        let version = "46f7877f051975e93307f2ece109bd694dbaa8c7e7a7b0e4f9a9f05df6408356"
        let approved = [1, 2].map {
            ShelfAttachment.Approval(track: String(format: "%032x", $0), version: version,
                                     picturesOnly: $0 == 1, fields: nil)
        }
        let rgb = Data([255, 0, 0])
        let art: [String: Any] = ["width": 1, "height": 1, "bytes": 3, "format": "rgb8-srgb",
                                   "origin": "embedded", "revision": "7fa54a42524916a1648ec76ce75d295024840b7a3a4f4bbaf3e43155d0014767"]
        let documents = try approved.indices.map { slot -> Data in
            var fields: [String: Any] = ["schema": 1, "source": "embedded", "credits": [],
                                         "track": approved[slot].track, "version": version]
            if slot == 0 { fields["art"] = art } else { fields["title"] = "Second" }
            return try JSONSerialization.data(withJSONObject: fields)
        }
        func request() -> Visit { player.prepareDisplay(page: page.id, rows: ids)! }
        func slots(_ visit: Visit, corrupt: Bool = false) -> [Slot] {
            [Slot(request: visit, slot: 0, document: documents[0], pixels: rgb, extra: nil),
             Slot(request: visit, slot: 1, document: documents[1], pixels: corrupt ? rgb : Data(), extra: nil)]
        }
        func show(_ visit: Visit, _ delivery: [Slot], _ until: ContinuousClock.Instant = .now + .seconds(60),
                  current: () -> Bool = { true }) -> Bool {
            player.previews.commit(visit, player: player, approved: approved, handoffs: delivery,
                                   albums: [.init(members: 3, representative: 0)],
                                   until: until, current: current)
        }
        func visible() -> Bool {
            guard let live = shelf.display, let pixels = live.albumCover(for: rows, source: key) else { return false }
            return live.entry(for: rows[0], source: key)?.image != nil &&
                live.entry(for: rows[1], source: key)?.image == nil &&
                live.entry(for: rows[1], source: key)?.title == "Second" &&
                !pixels.external && live.entry(for: rows[0], source: UUID()) == nil
        }
        try displayVisit(player, page, documents, version, rgb)
        precondition(player.prepareDisplay(page: page.id, rows: [ids[0], ids[0]]) == nil)
        precondition(player.prepareDisplay(page: page.id, rows: [UUID()]) == nil)
        precondition(player.prepareDisplay(page: page.id, rows: page.rows.prefix(17).map(\.id)) == nil)
        // A playing second song can lend its own front to the artist tile.
        // The image and button value must agree, even with no display visit.
        let artist = GalleryGroup(key: .artist("Demo"), lead: rows[0], tracks: rows)
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let front = context?.makeImage() else { throw LocalError.format }
        func tile(_ image: CGImage?, playing: UUID? = nil, switching: Bool = false) -> GallerySleeve {
            let preview = shelf.display?.entry(for: artist.lead, source: key)?.cover
            return GallerySleeve(row: artist.lead, group: artist, playing: playing ?? ids[1],
                                 front: image, switching: switching, opening: false, covers: preview.map { [$0] } ?? [])
        }
        let active = tile(front)
        precondition(active.front === front && active.description == "Embedded front cover")
        precondition(tile(nil).description == "MPX illustration")
        precondition(tile(front, playing: UUID()).description == "MPX illustration")
        let first = request()
        precondition(show(first, slots(first)) && visible())
        let withPreview = tile(front)
        precondition(withPreview.front === front && withPreview.description == "Embedded front cover")
        let changing = tile(front, switching: true)
        precondition(changing.front == nil && changing.covers.isEmpty && changing.description.isEmpty)
        let stopped = tile(nil)
        precondition(stopped.front == nil && stopped.covers.first?.image.width == 1 && stopped.description == "Embedded cover")
        let previous = shelf.display!
        let second = request()
        precondition(shelf.display == nil && previous.entry(for: rows[0], source: key) == nil)
        precondition(tile(nil).description == "MPX illustration" && tile(front).description == "Embedded front cover")
        precondition(!show(first, slots(first)) && show(second, slots(second)))
        player.previews.retire(first)
        precondition(!show(second, slots(second)) && visible())
        player.previews.retire(second)
        precondition(shelf.display == nil)
        for fault in 0...8 {
            let token = request()
            let values = slots(token)
            switch fault {
            case 0: precondition(!show(token, [values[0]]))
            case 1: precondition(!show(token, values.reversed()))
            case 2: precondition(!show(token, slots(token, corrupt: true)))
            case 3: precondition(!show(token, slots(first)))
            case 4: precondition(!show(token, values, .now))
            case 5: precondition(!show(token, values, .now + .seconds(310)))
            case 6:
                var calls = 0
                precondition(!show(token, values) {
                    calls += 1
                    precondition(shelf.display == nil)
                    return calls == 1
                })
                precondition(calls == 2)
            case 7:
                let restricted = approved.map {
                    ShelfAttachment.Approval(track: $0.track, version: version, picturesOnly: true, fields: nil)
                }
                precondition(!player.previews.commit(token, player: player, approved: restricted,
                    handoffs: values, until: .now + .seconds(60), current: { true }))
            default:
                precondition(!player.previews.commit(token, player: player, approved: approved.reversed(),
                    handoffs: values, until: .now + .seconds(60), current: { true }))
            }
            precondition(!show(token, values) && shelf.display == nil)
        }
        let extraRequest = request()
        let allowed = [approved[0], ShelfAttachment.Approval(
            track: approved[1].track, version: version, picturesOnly: false,
            fields: .init(catalogNumber: true, medium: false))]
        let label = Slot.Extra(track: approved[1].track, version: version, catalogNumber: "B-002", medium: nil)
        let extra = Slot(request: extraRequest, slot: 1, document: documents[1], pixels: Data(), extra: label)
        precondition(player.previews.commit(extraRequest, player: player, approved: allowed,
            handoffs: [slots(extraRequest)[0], extra], until: .now + .seconds(60), current: { true }))
        precondition(shelf.display?.entry(for: rows[1], source: key)?.catalogNumber == "B-002")
        let missing = request()
        precondition(!player.previews.commit(missing, player: player, approved: allowed,
            handoffs: slots(missing), until: .now + .seconds(60), current: { true }))
        let duplicate = request()
        let wrong = Slot(request: duplicate, slot: 0, document: documents[1], pixels: Data(), extra: nil)
        precondition(!show(duplicate, [slots(duplicate)[0], wrong]) && shelf.display == nil)
        let stale = request()
        var callbacks = 0
        precondition(!show(stale, slots(stale)) {
            callbacks += 1
            if callbacks == 2 {
                let newer = request()
                precondition(show(newer, slots(newer)))
            }
            return true
        })
        precondition(visible())
        let expired = request()
        precondition(show(expired, slots(expired), .now + .milliseconds(100)))
        try await Task.sleep(for: .milliseconds(150))
        precondition(shelf.display == nil)
        let final = request()
        precondition(show(final, slots(final)) && visible())
        player.stop()
        precondition(shelf.display == nil && source.requestCount == 3 && source.offsets.isEmpty && output.starts.isEmpty)
        // A new search invalidates the old request before the first reply,
        // including when the new catalog would have exactly the same keys.
        let fresh = try StreamScript(13, holdPage: true)
        await player.connect(fresh, label: "Replacement")
        guard let next = player.page else { throw LocalError.format }
        let changed = player.generation
        let nextIDs = next.rows.prefix(2).map(\.id)
        precondition(player.prepareDisplay(page: next.id, rows: ids) == nil)
        precondition(player.prepareDisplay(page: next.id, rows: [nextIDs[0], nextIDs[0]]) == nil)
        precondition(player.prepareDisplay(page: next.id, rows: next.rows.prefix(17).map(\.id)) == nil)
        let visit = player.prepareDisplay(page: next.id, rows: nextIDs)!
        precondition(show(visit, slots(visit)) && shelf.display != nil)
        let search = Task { await player.load(.search("other"), source: changed, displayed: next.id) }
        try await waitUntil { fresh.requestCount == 4 }
        precondition(shelf.display == nil && !show(visit, slots(visit)))
        fresh.release.signal()
        await search.value
        precondition(shelf.display == nil && fresh.offsets.isEmpty && output.starts.isEmpty)
        player.stop()
        print("PASS attached shelf, exact rows, complete approval, retirement, stale reply, no audio reads")
    }

    static func approvedNativeLabels() async throws {
        typealias Plan = ShelfAttachment.LabelDecision
        let source = try StreamScript(12, holdPage: true)
        let player = ListenerPlayer(output: StreamOutput())
        let shelf = ListenerShelf(player: player)
        await player.connect(source, label: "Synthetic")
        defer { player.stop() }
        guard let page = player.page else { throw LocalError.format }
        let tracks = page.rows.prefix(2).map(GalleryTrack.init)
        let version = "46f7877f051975e93307f2ece109bd694dbaa8c7e7a7b0e4f9a9f05df6408356"
        let challenge = Data(String(repeating: "a", count: 32).utf8)
        let rgb = Data([255, 0, 0])
        let keys = ["title", "albumartist", "album artist", "composer", "originalyear"]
        let long = String(repeating: "音", count: 512)
        let expected = [[long], ["A", "B"], ["A + B"], ["Cafe\u{301}", "Café"], []]
        func length(_ n: Int) -> Data { Data([UInt8(n / 256), UInt8(n % 256)]) }
        func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
        func section(_ fields: [[String]]) -> Data {
            var bytes = Data([UInt8(fields.count)])
            for (code, values) in zip([UInt8(1), 4, 6, 8, 14], fields) {
                bytes += Data([code, UInt8(values.count)])
                for value in values {
                    bytes += length(value.utf8.count)
                    bytes += Data(value.utf8)
                }
            }
            return bytes
        }
        let labels = section(expected)
        let invalid = [
            section([[long + "x"]]), section([["\u{200b}"]]), section([["x\u{202e}"]]),
            section([["a", "b"]]), section([["a"], Array(repeating: "a", count: 33)]),
            Data([1, 1, 1, 0, 2, 0xc0, 0x81]), Data([1, 1, 1, 2, 1, 0x61]),
        ]
        for bad in invalid {
            precondition(NativeTag.read(bad, approved: Array(keys.prefix(Int(bad.first!)))) == nil)
        }
        precondition(NativeTag.read(Data([2, 1, 0, 1, 0]), approved: ["title", "title"]) == nil)
        precondition(NativeTag.read(labels + Data([0]), approved: keys) == nil)
        precondition(NativeTag.read(Data([1, 24, 0]), approved: ["comment"]) == nil)

        let identity = String(repeating: "e", count: 64)
        var rules = [Plan.Row]()
        var packets = [Data]()
        for i in tracks.indices {
            let track = String(format: "%032x", i + 1)
            let picture: [String: Any] = ["width": 1, "height": 1, "bytes": 3, "format": "rgb8-srgb",
                                         "source": identity, "origin": "embedded",
                                         "revision": "7fa54a42524916a1648ec76ce75d295024840b7a3a4f4bbaf3e43155d0014767"]
            let doc: [String: Any] = ["schema": 1, "source": "embedded", "credits": [],
                                      "track": track, "version": version, "art": picture]
            let text = try JSONSerialization.data(withJSONObject: doc)
            let extra = i == 0 ? labels : Data([0])
            rules.append(Plan.Row(track: track, version: version, fields: i == 0 ? keys : [],
                                  documentHash: digest(text), pixelHash: digest(rgb), labelHash: digest(extra)))
            var packet = Data("MPXD".utf8) + Data([2, 1, UInt8(i), 2, 0, 0])
            packet += length(text.count) + length(rgb.count) + length(extra.count)
            packet += challenge + text + rgb + extra
            packets.append(packet)
        }
        func request() -> Plan {
            let visit = player.prepareDisplay(page: page.id, rows: tracks.map(\.id))!
            return Plan(request: visit, challenge: challenge, rows: rules)
        }
        func deliver(_ decision: Plan, _ data: [Data], _ lifetime: Int = 60,
                     current: () -> Bool = { true }) -> Bool {
            player.previews.commitLabels(decision, player: player, packets: data,
                                         until: .now + .seconds(lifetime), current: current)
        }
        for offset in [4, 6, 8, 10, 14, 16, 48, packets[0].count - labels.count - 1, packets[0].count - 1] {
            let decision = request()
            var altered = packets[0]
            altered[offset] ^= 1
            precondition(!deliver(decision, [altered, packets[1]]))
            precondition(!deliver(decision, packets) && shelf.display == nil)
        }
        // Still well-formed, valid UTF-8. Only the authenticated digest
        // distinguishes this text from the approved repeated credit.
        var changed = packets[0]
        let marker = Data("A + B".utf8)
        guard let place = changed.range(of: marker) else { throw LocalError.format }
        changed[place.lowerBound] = 67
        precondition(!deliver(request(), [changed, packets[1]]), "changed approved value")
        var changedOrigin = packets[0]
        guard let origin = changedOrigin.range(of: Data("\"origin\":\"embedded\"".utf8)) else {
            throw LocalError.format
        }
        changedOrigin.replaceSubrange(origin, with: Data("\"origin\":\"external\"".utf8))
        precondition(!deliver(request(), [changedOrigin, packets[1]]), "changed picture origin")
        precondition(!deliver(request(), [packets[0]]))
        precondition(!deliver(request(), Array(packets.reversed())))
        precondition(!deliver(request(), packets, 0))
        precondition(!deliver(request(), packets, 310))
        var calls = 0
        precondition(!deliver(request(), packets) {
            calls += 1
            return calls < 3
        })
        let stale = request(), live = request()
        precondition(!deliver(stale, packets) && shelf.display == nil)
        precondition(deliver(live, packets.map { (Data([1]) + $0).dropFirst() }))
        player.previews.retire(stale.request)
        let first = shelf.display?.entry(for: tracks[0], source: player.generation)
        let second = shelf.display?.entry(for: tracks[1], source: player.generation)
        guard let native = first?.native else { throw LocalError.format }
        precondition(first?.image != nil && second?.image != nil && second?.native.isEmpty == true)
        precondition(native.map(\.key) == keys && native.count == expected.count)
        for (field, originals) in zip(native, expected) {
            precondition(field.values.count == originals.count)
            for (value, original) in zip(field.values, originals) {
                precondition(value.utf8.elementsEqual(original.utf8))
            }
        }
        player.previews.retire(live.request)
        precondition(shelf.display == nil)
        typealias AlbumPlan = ShelfAttachment.LabelAlbumDecision
        let rows = page.rows.prefix(4).map(GalleryTrack.init)
        let release = String(repeating: "1", count: 32)
        let members = rows.enumerated().map { index, row in
            ShelfDisplay.Edition.Member(track: String(format: "%032x", index + 1),
                                        version: version, page: page, row: row.id)
        }
        let grouped = packets.enumerated().map { index, packet in
            var row = packet
            row[5] = index == 1 ? 4 : 3
            row[9] = 4
            return row
        }
        func joint(_ data: [Data], roster: [ShelfDisplay.Edition.Member], nominee: Int = 1,
                   source: String, origin: String = "embedded", key: String) -> Bool {
            let edition = ShelfDisplay.Edition(members: roster, representative: nominee)
            let plan = AlbumPlan(labels: request(), release: key, source: source, origin: origin, edition: edition)
            return player.previews.commitLabelAlbum(plan, player: player, packets: data,
                                                    until: .now + .seconds(30), current: { true })
        }
        precondition(shelf.display?.albumCover(for: rows, source: player.generation) == nil)
        precondition(rows.count == 4)
        precondition(!deliver(request(), grouped))
        precondition(!joint(packets, roster: members, source: identity, key: release))
        precondition(!joint(grouped, roster: members, nominee: 0, source: identity, key: release), "wrong nominee")
        precondition(!joint(grouped, roster: members, source: identity, key: "bad"))
        precondition(!joint(grouped, roster: members, source: identity, origin: "external", key: release), "wrong origin")
        precondition(!joint(grouped, roster: members, source: String(repeating: "c", count: 64), key: release))
        precondition(!joint(grouped, roster: Array(members.dropLast()), source: identity, key: release))
        precondition(!joint(grouped, roster: Array(members.dropLast()) + [members[1]], source: identity, key: release))
        var wrong = members
        wrong[3] = ShelfDisplay.Edition.Member(track: members[3].track, version: String(repeating: "c", count: 64),
                                                page: page, row: members[3].row)
        precondition(!joint(grouped, roster: wrong, source: identity, key: release))
        var bad = grouped
        bad[1][9] = 3
        precondition(!joint(bad, roster: members, source: identity, key: release))
        precondition(shelf.display == nil)
        precondition(joint(grouped, roster: members, source: identity, key: release), "complete roster")
        guard let liveDisplay = shelf.display else { throw LocalError.format }
        precondition(liveDisplay.albumCover(for: rows, source: player.generation) != nil)
        precondition(liveDisplay.albumCover(for: tracks, source: player.generation) == nil)
        precondition(liveDisplay.entry(for: rows[2], source: player.generation) == nil)
        precondition(liveDisplay.entry(for: rows[3], source: player.generation) == nil)
        liveDisplay.update(source: player.generation, pages: [])
        precondition(liveDisplay.albumCover(for: rows, source: player.generation) == nil)
    }


    static func run() async throws {
        try await approvedShelf()
        try await approvedNativeLabels()
        try await localPreview()
        try await waveStart()
        try await waveReadAhead()
        try await flacBlocks()
        try await flacIntegration()
        try await selectionCancellation()
        try await catalogEvents()
        try await selectionEvents()
        let output = StreamOutput()
        let player = ListenerPlayer(output: output)
        // Hold the second page across a double tap, cancellation or
        // replacement. A completed page must also invalidate delayed taps.
        for scenario in 0...2 {
            let paged = try StreamScript(5, holdPage: true)
            await player.connect(paged, label: "Library")
            let key = player.generation
            guard let page = player.page, page.hasNext else { throw LocalError.format }
            let turn = Task { await player.load(.next(page), source: key, displayed: page.id) }
            try await waitUntil { paged.requestCount == 4 }
            precondition(player.phase == .browsing && player.rows.isEmpty)
            await player.load(.next(page), source: key, displayed: page.id)
            if scenario == 0 {
                paged.release.signal()
            } else if scenario == 1 {
                turn.cancel()
            } else {
                await player.connect(try StreamScript(6), label: "Replacement")
            }
            await turn.value
            await player.load(.next(page), source: key, displayed: page.id)
            await player.load(.search("old"), source: key, displayed: page.id)
            await player.select(page.rows[0])
            precondition(paged.requestCount == 4 && output.starts.isEmpty)
            switch scenario {
            case 0: precondition(player.page?.number == 2 && player.rows.count == 1 && paged.active)
            case 1: precondition(!paged.active && player.phase == .failed && player.rows.isEmpty)
            default: precondition(!paged.active && player.page?.number == 1 && player.label == "Replacement")
            }
        }
        var otherVisit: ListenerPage?
        for delayed in [true, false] {
            let channel = try StreamScript(19, holdPage: true, revisit: true)
            let sink = StreamOutput()
            let shelf = ListenerPlayer(output: sink)
            await shelf.connect(channel, label: "Demo")
            let initial = shelf.page!, key = shelf.generation
            let advance = Task { await shelf.load(.next(initial), source: key, displayed: initial.id) }
            try await waitUntil { channel.requestCount == 4 }
            var admitted = [Int]()
            if delayed {
                await shelf.chooseVisible(initial.rows[0].id, source: key) { admitted.append(0) }
                await shelf.chooseVisible(initial.rows[6].id, source: key) { admitted.append(1) }
                precondition(admitted == [0, 1] && sink.starts.isEmpty)
            }
            channel.release.signal()
            let selection = Task {
                await advance.value
                if !delayed {
                    precondition(shelf.pages.count == 2)
                    await shelf.chooseVisible(initial.rows[6].id, source: UUID()) { admitted.append(8) }
                    precondition(channel.requestCount == 4 && admitted.isEmpty)
                    await shelf.chooseVisible(initial.rows[6].id, source: key) { admitted.append(1) }
                }
            }
            try await waitUntil { channel.requestCount == 5 }
            // A second occurrence and an unrelated tap cannot replace the
            // occurrence being verified during the earlier-page revisit.
            await shelf.chooseVisible(initial.rows[6].id, source: key) { admitted.append(2) }
            await shelf.chooseVisible(initial.rows[0].id, source: key) { admitted.append(3) }
            precondition(admitted == (delayed ? [0, 1] : [1]) && sink.starts.isEmpty)
            channel.release.signal()
            await selection.value
            precondition(sink.starts == [0] && channel.requestCount == 7 && channel.offsets == [0])
            precondition(shelf.pages.count == 2 && shelf.stream?.recording.row.id == shelf.pages[0].rows[6].id)
            precondition(shelf.pages[0].id != initial.id && shelf.pages[1].rows.map(\.displayOrder) == [33])
            playlists(initial, shelf.pages[0], otherVisit)
            otherVisit = initial
            // An album can return on a later page. Feed keeps the original
            // sequence while Albums groups all its tracks together.
            let rows = shelf.pages.flatMap(\.rows).map(GalleryTrack.init)
            let feed = GalleryGroup.collect(rows, adjacent: true)
            precondition(feed.map { $0.tracks.count } == [31, 1, 1])
            precondition(feed.flatMap(\.tracks).map(\.id) == rows.map(\.id))
            let continuous = rows.filter { $0.order != 32 }
            precondition(GalleryGroup.collect(continuous, adjacent: true).count == 1)
            precondition(GalleryGroup.collect(rows).map { $0.tracks.count } == [32, 1])
            // Hiding the lead and reversing the order preserves the selection.
            for artist in [true, false] {
                let chosen = GalleryGroup.collect(rows, byArtist: artist)[0]
                let revised = GalleryGroup.collect(rows.dropFirst().reversed(), byArtist: artist)[0]
                precondition(revised.id != chosen.id && revised.key == chosen.key)
            }
            // Later rows remain searchable, without granting a second start.
            await shelf.chooseVisible(shelf.pages[1].rows[0].id, source: key)
            precondition(sink.starts == [0] && channel.requestCount == 7)
            shelf.receive(.servicesLost)
            precondition(shelf.phase == .stopped && !shelf.connected && shelf.stream == nil)
            precondition(shelf.pages.isEmpty && !channel.active)
        }
        print("PASS retained search, last tap during fetch, single selection and interruption cleanup")
        let browse = try StreamScript(7, holdPage: true)
        let selected = StreamOutput()
        let secondPage = ListenerPlayer(output: selected)
        await secondPage.connect(browse, label: "Playback")
        guard let visible = secondPage.page else { throw LocalError.format }
        browse.release.signal()
        await secondPage.load(.next(visible), source: secondPage.generation, displayed: visible.id)
        await secondPage.select(secondPage.rows[0])
        precondition(browse.requestCount == 6 && browse.offsets == [0] && selected.starts == [0])
        secondPage.stop()
        let first = try StreamScript(1, hold: 2)
        await player.connect(first, label: "First")
        precondition(player.phase == .results && first.offsets.isEmpty && output.starts.isEmpty)
        let previous = player.generation
        let row = player.rows[0]
        await player.load(.search(String(repeating: "a", count: 257)), source: previous, displayed: player.page?.id)
        precondition(player.rows[0].id == row.id && first.active && first.requestCount == 3)
        await player.select(row)
        guard let stream = player.stream else { throw LocalError.format }
        precondition(player.phase == .playing && first.offsets == [0])
        let stale = stream.recording.attempt
        let blocked = Task { try await stream.read(frame: 0, attempt: stale) }
        try await waitUntil { first.offsets.count == 2 }
        // A rapid sequence of seeks must not enqueue a range per stale play.
        var seeks: [Task<[UInt8], Error>] = []
        for index in 1...100 {
            player.seek(Double(index) / 40, selection: row.id)
            let frame = stream.format.startFrame(at: player.position)
            let attempt = stream.recording.attempt
            seeks.append(Task { try await stream.read(frame: frame, attempt: attempt) })
            await Task.yield()
        }
        let current = seeks.removeLast()
        first.release.signal()
        let last = try await current.value
        precondition(last.count == 17640 && last.allSatisfy({ $0 == 0 }))
        for task in seeks + [blocked] {
            do { _ = try await task.value; preconditionFailure("Stale read escaped") }
            catch is CancellationError { }
        }
        precondition(first.offsets == [0, 44, 441044] && output.starts.last == 2.5)
        first.limit(.milliseconds(399))
        precondition(stream.recording.admits(3) && !stream.recording.admits(4))
        precondition(!stream.recording.admits(5) && !stream.recording.admits(0))
        first.limit(.milliseconds(400))
        precondition(stream.recording.admits(4))
        output.position = 24256.0 / 44100
        player.pause()
        player.play()
        guard let resumed = output.starts.last else { throw LocalError.format }
        let resumedFrame = stream.format.startFrame(at: resumed)
        precondition(resumedFrame == 24256)
        _ = try await stream.read(frame: resumedFrame, attempt: stream.recording.attempt)
        precondition(first.offsets.last == 44 + 24256 * 4)
        player.pause()
        output.position = 0
        let second = try StreamScript(2, fail: 3)
        await player.connect(second, label: "Second")
        await player.load(.search("first only"), source: previous, displayed: player.page?.id)
        await player.select(row)
        precondition(!first.active && player.phase == .results)
        await player.select(player.rows[0])
        guard let replacement = player.stream else { throw LocalError.format }
        output.callbacks[0](.failed)
        player.seek(2, selection: row.id)
        precondition(player.phase == .playing && player.position == 0)
        let decoder = Decoder(stream: replacement, start: 110250)
        let buffer = try await decoder.next()
        precondition(buffer.frameLength == 4410 && second.offsets == [0, 441044])
        // The first validated range supplies the rest of the initial fill.
        for _ in 1..<4 {
            let size = try await silentBlock(decoder)
            precondition(size == 4410 && second.offsets == [0, 441044])
        }
        do { _ = try await decoder.next(); preconditionFailure("Truncated frame accepted") } catch {}
        try await waitUntil { player.phase == .failed }
        precondition(!second.active && player.stream == nil && player.rows.isEmpty)
        let held = try StreamScript(3, hold: 1)
        await player.connect(held, label: "Third")
        let start = player.rows[0]
        let preparing = Task { await player.select(start) }
        try await waitUntil { held.offsets == [0] }
        let count = output.starts.count
        player.receive(.interruptionEnded)
        precondition(held.active)
        player.receive(.unplugged)
        await preparing.value
        precondition(!held.active && player.phase == .stopped && output.starts.count == count)
        for failure in [false, true] {
            let channel = try StreamScript(4, hold: 2)
            await player.connect(channel, label: "Fourth")
            await player.select(player.rows[0])
            guard let active = player.stream else { throw LocalError.format }
            let reading = Task { try await active.read(frame: 0, attempt: active.recording.attempt) }
            try await waitUntil { channel.offsets.count == 2 }
            if failure { channel.cancel() } else { player.stop() }
            do { _ = try await reading.value; preconditionFailure("Retired read accepted") } catch {}
            try await waitUntil { player.phase == (failure ? .failed : .stopped) }
            precondition(!channel.active && player.stream == nil)
        }
        print("PASS listener selection, 100 seeks, source switch, late callbacks, stop, denial and truncation")
    }
}
