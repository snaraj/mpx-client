import Foundation

@MainActor
enum DiagnosticsTests {
    static func run() async throws {
        try livePipe()
        separateJournals()
        try await ListenerStreamTests.midPlayDiagnostics()
        var instant = ContinuousClock.now
        let recorder = PlaybackJournal(now: { instant })
        precondition(recorder.mode == .off && recorder.snapshot() == nil && recorder.begin() == nil)
        precondition(MemoryLayout<PlaybackRecord?>.stride <= 64)
        let source = UUID()
        let replaced = UUID()
        recorder.offerTiming(for: replaced)
        recorder.allowTiming(for: replaced)
        precondition(recorder.permission == nil)
        recorder.start()
        recorder.allowTiming(for: replaced)
        let pending = recorder.permission!
        recorder.offerTiming(for: source)
        precondition(!pending.claim(at: instant))
        recorder.allowTiming(for: replaced)
        precondition(recorder.permission == nil)
        recorder.allowTiming(for: source)
        recorder.withdrawTiming(for: replaced)
        precondition(recorder.permission != nil)
        let old = recorder.begin()!
        instant += .milliseconds(7)
        recorder.add(old, .firstByte, .ok, duration: 6)
        let initial = recorder.snapshot()!
        let text = initial.jsonLines()
        precondition(text.contains("\"duration_ms\":6") && text.contains("\"ms\":7"))
        let permission = recorder.timing(for: old, source: source)!
        recorder.clear()
        precondition(!permission.claim(at: instant) && recorder.permission == nil)
        recorder.allowTiming(for: source)
        precondition(recorder.timing(for: old, source: source) == nil)
        recorder.cancelTiming()
        recorder.add(old, .engine, .failed)
        precondition(!recorder.current(initial) && recorder.snapshot()!.records.isEmpty)
        let play = recorder.begin()!
        recorder.add(play, .empty, .failed, queued: 0)
        recorder.add(play, .empty, .failed, queued: 0)
        recorder.add(play, .refill, .pending)
        for _ in 0..<10_000 {
            let rejected = recorder.begin()!
            recorder.add(rejected, .admission, .rejected)
        }
        let report = recorder.snapshot()!
        let records = report.records
        precondition(records.count <= 512 && report.lost + records.count == 20_003 && report.suppressed == 1)
        precondition(records.prefix(2).map(\.stage) == [.play, .empty] && report.critical > 0)
        precondition(records[1].explanation.contains("queue ran out"))
        precondition(records.last?.explanation.contains("authorize") == true)
        let export = report.jsonLines()
        precondition(export.utf8.count <= 256 * 1024 && export.contains("\"complete\":false"))
        let lines = export.split(separator: "\n")
        let keys: Set<String> = ["v","src","seq","ms","op","event","result","q","duration_ms",
                                 "lost","overwritten","critical_lost","contended","writer_dropped",
                                 "expired","suppressed","complete"]
        for (number, line) in lines.enumerated() {
            let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            precondition(line.utf8.count < 512 && row["seq"] as? Int == number && row["v"] as? Int == 1)
            precondition(Set(row.keys).isSubset(of: keys))
        }
        precondition(lines.count == records.count + 2)
        recorder.stop()
        recorder.add(play, .end, .ok)
        precondition(recorder.snapshot()?.jsonLines() == export && recorder.begin() == nil)
        instant += .seconds(300)
        precondition(recorder.snapshot() == nil && !recorder.current(report))
        recorder.start()
        _ = recorder.begin()
        recorder.allowTiming(for: source)
        let expiring = recorder.permission!
        instant += .seconds(301)
        precondition(!expiring.claim(at: instant))
        precondition(recorder.snapshot()?.records.isEmpty == true)
        instant += .seconds(600)
        precondition(recorder.begin() == nil && recorder.mode == .stopped)
        recorder.disable()

        let journal = PlaybackJournal.shared
        journal.start()
        defer { journal.disable() }
        let pipe = openPipe(journal)
        journal.grantLive()
        let player = try await ListenerStreamTests.preview(paused: true)
        let sample = readPipe(pipe)
        precondition(sample.contains("stream.prepare") && sample.contains("play.paused"))
        precondition(!sample.contains("Demo") && !sample.contains("demo"))
        journal.revokeLive()
        close(pipe)
        let remote = journal.snapshot()!
        precondition(remote.records.map(\.stage).contains(.prepare))
        precondition(remote.records.map(\.stage).contains(.probe))
        precondition(remote.records.last?.stage == .pause && !remote.jsonLines().contains("Demo"))
        player.play()
        player.receive(.unplugged)
        let interrupted = journal.snapshot()!.records.suffix(3)
        precondition(interrupted.map(\.stage) == [.route, .interrupted, .end])
        precondition(interrupted.first?.result == .unavailable)
        player.stop()
        print("PASS private diagnostic export, stale attempts, stream, expiry, overflow and revocation",
              records.count, "records", export.utf8.count, "bytes")
    }

    private static func separateJournals() {
        let first = PlaybackJournal(), second = PlaybackJournal()
        let a = openPipe(first), b = openPipe(second)
        defer { first.disable(); second.disable(); close(a); close(b) }
        first.start()
        second.start()
        first.grantLive()
        second.grantLive()
        let one = first.begin()!, two = second.begin()!
        precondition(first.epoch == second.epoch && one != two)
        precondition(second.continuing(one) == nil && second.continuing(two) == two)
        let source = UUID()
        second.offerTiming(for: source)
        second.allowTiming(for: source)
        precondition(second.timing(for: one, source: source) == nil)
        precondition(second.timing(for: two, source: source) != nil)
        first.add(two, .read, .failed)
        second.add(one, .engine, .failed)
        precondition(first.step(.revisit, after: two) == nil && second.step(.play, after: one) == nil)
        precondition(!first.current(second.snapshot()!) && !second.current(first.snapshot()!))
        precondition(first.snapshot()!.records.count == 1 && second.snapshot()!.records.count == 1)
        first.revokeLive()
        second.add(two, .drain, .ok)
        let left = readPipe(a), right = readPipe(b)
        precondition(left.contains("live.end") && !left.contains("input.read") && !left.contains("output.drain"))
        precondition(!right.contains("live.end") && !right.contains("output.engine") && right.contains("output.drain"))
        precondition(!right.contains(source.uuidString))
    }

    static func openPipe(_ journal: PlaybackJournal) -> Int32 {
        var fds = [Int32](repeating: -1, count: 2)
        precondition(Darwin.pipe(&fds) == 0)
        precondition(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0)
        let flag = "--diagnostics-fd=\(fds[1])"
        journal.live.prepare(["--diagnostics-fd=\(fds[0])"])
        journal.live.prepare([flag, flag])
        journal.live.prepare(["--diagnostics-fd=1"])
        precondition(journal.live.state == .unavailable)
        journal.live.prepare([flag])
        precondition(journal.live.state == .ready)
        return fds[0]
    }

    private static func readPipe(_ fd: Int32) -> String {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = read(fd, &bytes, bytes.count)
        if count < 0 { precondition(errno == EAGAIN) }
        return String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
    }

    private static func livePipe() throws {
        guard let file = tmpfile() else { throw CocoaError(.fileWriteUnknown) }
        defer { fclose(file) }
        let noPipe = PlaybackJournal()
        noPipe.live.prepare(["--diagnostics-fd=\(fileno(file))"])
        noPipe.start()
        noPipe.grantLive()
        _ = noPipe.begin()
        precondition(noPipe.live.state == .unavailable && ftell(file) == 0)
        noPipe.disable()
        // A live grant covers future events even if the underlying operation
        // began earlier. Never replay the earlier row to the new reader.
        do {
            let journal = PlaybackJournal()
            let reader = openPipe(journal)
            defer { journal.disable(); close(reader) }
            journal.start()
            let underway = journal.begin()!
            journal.grantLive()
            journal.add(underway, .route, .unavailable)
            let rows = readPipe(reader)
            precondition(rows.contains("live.begin") && rows.contains("output.route"))
            precondition(!rows.contains("play.requested"))
        }
        var now = ContinuousClock.now
        for stop in 0..<5 {
            let journal = PlaybackJournal(now: { now })
            let fd = openPipe(journal)
            defer { close(fd) }
            journal.grantLive()
            journal.start()
            _ = journal.begin(.catalog)
            precondition(readPipe(fd).isEmpty)
            journal.grantLive()
            let attempt = journal.begin()!
            journal.add(attempt, .firstByte, .ok, duration: 53, split: RangeSplit(wait: 53173, arrival: 53000, server: 40300))
            let output = readPipe(fd)
            precondition(!output.contains("catalog") && output.contains(#""residual_us":12700"#))
            let lines = output.split(separator: "\n")
            precondition(lines.count == 3)
            for (index, line) in lines.enumerated() {
                let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
                precondition(row["seq"] as? Int == index && line.utf8.count <= 512)
                precondition(row["op"] as? Int == (index == 0 ? 0 : 1))
            }
            switch stop {
            case 0: journal.revokeLive()
            case 1: journal.stop()
            case 2: journal.clear()
            case 3: journal.disable()
            default: now += .seconds(120)
            }
            _ = journal.begin(.engine, .failed)
            journal.grantLive()
            let tail = readPipe(fd)
            precondition(tail.contains("live.end") && !tail.contains("output.engine") && !tail.contains("live.begin"))
            precondition(journal.live.state == .ended)
            journal.disable()
        }

        let storm = PlaybackJournal(now: { now })
        let full = openPipe(storm)
        storm.start()
        storm.grantLive()
        let operation = storm.begin()!
        for _ in 0..<100 {
            for _ in 0..<100 {
                storm.add(operation, .low, .ok)
                storm.add(operation, .refill, .ok)
            }
            now += .seconds(1)
        }
        let snapshot = storm.snapshot()!
        precondition(snapshot.records.count <= 512 && snapshot.records.count + snapshot.lost == 20_001)
        // More losses than the rate cap alone means the writer also met a full pipe.
        precondition(storm.live.dropped > 20_001 - 3_200 && storm.live.state == .sharing)
        while !readPipe(full).isEmpty {}
        storm.add(operation, .end, .ok)
        precondition(readPipe(full).contains(#""writer_dropped":\#(storm.live.dropped)"#))
        close(full)
        storm.add(operation, .engine, .failed)
        precondition(storm.live.state == .ended && storm.mode == .recording)
        precondition(storm.snapshot()!.records.last?.stage == .engine)
        storm.disable()
        print("PASS anonymous live pipe, no replay, expiry, revocation, bounded loss and reader failure")
    }
}
