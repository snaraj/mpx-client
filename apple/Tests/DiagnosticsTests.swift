import Foundation

@MainActor
enum DiagnosticsTests {
    static func run() async throws {
        var instant = ContinuousClock.now
        let recorder = PlaybackJournal(now: { instant })
        precondition(recorder.mode == .off && recorder.snapshot() == nil && recorder.begin() == nil)
        precondition(MemoryLayout<PlaybackRecord?>.stride <= 64)
        recorder.start()
        let old = recorder.begin()!
        instant += .milliseconds(7)
        recorder.add(old, .firstByte, .ok, duration: 6)
        let initial = recorder.snapshot()!
        let text = initial.jsonLines()
        precondition(text.contains("\"duration_ms\":6") && text.contains("\"ms\":7"))
        recorder.clear()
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
        recorder.start(inProgress: true)
        instant += .seconds(301)
        precondition(recorder.snapshot()?.records.isEmpty == true)
        instant += .seconds(600)
        precondition(recorder.begin() == nil && recorder.mode == .stopped)
        recorder.disable()

        let journal = PlaybackJournal.shared
        journal.start()
        defer { journal.disable() }
        let player = try await ListenerStreamTests.preview(paused: true)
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
}
