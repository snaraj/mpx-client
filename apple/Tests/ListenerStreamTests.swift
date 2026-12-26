import AVFoundation
import Foundation

// Recorded synthetic observer metadata. The range fixture is generated
// independently and never opens a file or a socket for the selected copy.
private final class StreamScript: ListenerChannel, @unchecked Sendable {
    let server: UInt64
    let library = "demo"
    let session: UInt8 = 2
    private let replies: [Data]
    private let track: String
    private let digest: String
    private let media: Data
    private let lock = NSLock()
    private var live = true
    private var retired: (@Sendable () -> Void)?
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
    var offsets: [UInt64] { lock.withLock { trace } }

    init(_ server: UInt64, hold: Int? = nil, fail: Int? = nil, holdPage: Bool = false,
         holdDetail: Bool = false, delayRetiredReply: Bool = false) throws {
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
        track = copy["id"] as! String
        digest = copy["sha256"] as! String
        var script = try [response("playlist", 1), response("listener", 6)]
        let search = try response("playlist", 3)
        if holdPage {
            typealias Fields = [String: Any]
            let root = try JSONSerialization.jsonObject(with: search) as! Fields
            let row = ((root["result"] as! Fields)["items"] as! [Fields])[0]
            func page(_ range: ClosedRange<Int>, _ next: Any) throws -> Data {
                let items = range.map { index in
                    var item = row
                    if index <= 32 { item["id"] = String(format: "%032x", index) }
                    item["seq"] = index
                    return item
                }
                return try JSONSerialization.data(withJSONObject: ["ok": true, "result": ["items": items, "next": next]]) + Data([10])
            }
            var prepared = copy
            prepared["seq"] = 33
            let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "result": prepared]) + Data([10])
            script += try [page(1...32, 32), page(33...33, NSNull()), reply]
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

    func exchange(_ request: Data, limit: Int) throws -> Data {
        let index = lock.withLock {
            defer { next += 1 }
            return next
        }
        if (holdPage && index == 3) || (holdDetail && index == replies.count - 1) {
            guard release.wait(timeout: .now() + 5) == .success else { throw LocalError.file }
        }
        if holdPage && index == 4 {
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
        let trailer = #"{"ok":true,"result":{"mime":"audio/wav","offset":\#(offset),"sha256":"\#(digest)","size":705644,"track":"\#(track)"}}"#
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
enum ListenerStreamTests {
    private static func waitUntil(_ done: @MainActor () -> Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(3))
        while !done() {
            guard .now < stop else { throw LocalError.output }
            try await Task.sleep(for: .milliseconds(1))
        }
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

        enum Action: CaseIterable { case cancel, stop, replace }
        for detail in [true, false] {
            for action in Action.allCases {
                let channel = try StreamScript(9, hold: detail ? nil : 1,
                                               holdDetail: detail, delayRetiredReply: action == .replace)
                await player.connect(channel, label: "Original")
                let selected = player.rows[0]
                let key = player.generation
                let starts = output.starts.count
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
        let starts = output.starts.count
        await player.select(player.rows[0])
        precondition(!truncated.active && player.phase == .failed && output.starts.count == starts)
        precondition(truncated.requestCount == 5 && truncated.offsets == [0])
        let fresh = try StreamScript(12)
        await player.connect(fresh, label: "Fresh")
        await player.select(player.rows[0])
        precondition(player.phase == .playing && fresh.active && output.starts.count == starts + 1)
        player.stop()
        print("PASS cancelled selection, detail and first range, stop, delayed replacement and fresh selection")
    }

    static func run() async throws {
        try await selectionCancellation()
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
        player.pause()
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
