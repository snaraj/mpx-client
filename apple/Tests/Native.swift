import AVFoundation
import CryptoKit
import ImageIO
import SwiftUI

// Synthetic vectors only. All writable state lives in a fresh temporary folder.
private func wave(_ bits: UInt16, silent: Bool = false) -> Data {
    var bytes = Data()
    func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
    let bytesPerFrame = bits / 4
    let length = UInt32(bytesPerFrame) * 4000
    bytes.append(contentsOf: "RIFF".utf8)
    put(length + 36)
    bytes.append(contentsOf: "WAVEfmt ".utf8)
    put(UInt32(16))
    put(UInt16(1))
    put(UInt16(2))
    put(UInt32(8000))
    put(UInt32(8000) * UInt32(bytesPerFrame))
    put(bytesPerFrame)
    put(bits)
    bytes.append(contentsOf: "data".utf8)
    put(length)
    for _ in 0..<4000 {
        if silent { bytes.append(Data(count: Int(bytesPerFrame))) }
        else if bits == 16 { put(Int16.min); put(Int16.max) }
        else { bytes.append(contentsOf: [0, 0, 128, 255, 255, 127]) }
    }
    return bytes
}

private func reject(_ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Unexpected acceptance") } catch {}
}

// Deliver callbacks deterministically, including stale callbacks after stop.
@MainActor
private final class TestOutput: PlaybackOutput {
    var starts: [Double] = []
    var callbacks: [(Output.Event) -> Void] = []
    var stops: [Bool] = []
    var cursor: Double = 0
    var canSample = false
    var position: Double? {
        precondition(canSample, "Attempted to sample a graph during reset or preparation")
        return cursor
    }
    var onStop: (() -> Void)?
    func stop(discardGraph: Bool) {
        stops.append(discardGraph)
        let callback = onStop
        onStop = nil
        callback?()
    }
    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        starts.append(seconds)
        callbacks.append(notify)
    }
}

@main @MainActor
struct Native {
    static func verifyRenderClock() {
        var empty = AudioTimeStamp()
        let pending = AVAudioTime(audioTimeStamp: &empty, sampleRate: 44_100)
        let host = AVAudioTime(hostTime: 1)
        let sample = AVAudioTime(sampleTime: 441, atRate: 44_100)
        let both = AVAudioTime(hostTime: 2, sampleTime: 882, atRate: 44_100)
        for time in [nil, pending] {
            precondition(Output.renderedSample(time) { _ in
                preconditionFailure("Converted an uninitialized render time")
            } == nil)
        }
        for time in [host, sample, both] {
            precondition(Output.renderedSample(time) { $0 === time ? sample : nil } == 441)
        }
        precondition(Output.renderedSample(both) { _ in nil } == nil)
        precondition(Output.renderedSample(both) { _ in host } == nil)
    }

    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--diagnostics-workload" {
            try await ListenerStreamTests.diagnosticsWorkload(CommandLine.arguments[2])
            return
        }
        if CommandLine.arguments.contains("--manual-next") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let files = try [UInt16(16), 24].map { bits in
                let url = root.appendingPathComponent("fixture-\(bits).wav")
                try wave(bits, silent: true).write(to: url, options: .withoutOverwriting)
                return url
            }
            for line in try await MeasuredOutput.manualNext(files) { print(line) }
            return
        }
        if CommandLine.arguments.contains("--admission-only") {
            do { try await ListenerStreamTests.outputAdmission() }
            catch let failure as ListenerStreamTests.AdmissionFailure {
                print("Output admission mismatch: \(failure)")
                exit(42)
            }
            return
        }
        for rows in [0, 1_000, 100_000, 1_000_000] {
            let limit = 192 * 1024 * 1024 + rows * 256
            precondition(!trialFits(rows, process: 0))
            precondition(!trialFits(rows, process: limit))
            precondition(trialFits(rows, process: limit + 1))
            precondition(!trialFits(rows, process: 0, simulatorFree: 0))
            precondition(!trialFits(rows, process: limit + 1, simulatorFree: limit))
            precondition(!trialFits(rows, process: limit, simulatorFree: limit + 1))
            precondition(trialFits(rows, process: 0, simulatorFree: limit + 1))
        }
        try await DiagnosticsTests.run()
        verifyRenderClock()
        try await ListenerCatalogTests.run()
        try await ListenerWorker().run {
            try ListenerReceiptTests.run()
            try ListenerBookmarkTests.run()
            ListenerTransportTests.run()
        }
        try await ListenerReceiptTests.arrivals()
        try await ListenerBookmarkTests.presentation()
        await iconChecks()
        try await ListenerStreamTests.run()
        try verifySeekInput()
        WaveSeriesTests.run()
        print(try LocalChecks.run())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try verifyRestartRecords(root)
        let library = Library(folder: root)
        let file = root.appendingPathComponent("Still Water.wav")
        for bits: UInt16 in [16, 24] {
            let input = wave(bits)
            try input.write(to: file)
            let item = try library.copy(file, available: Library.quota)
            let original = try Data(contentsOf: file)
            let copy = try Data(contentsOf: library.file(item.id))
            precondition(copy == original && original == input && item.matches("water"))
            let decoder = try Decoder(path: library.file(item.id), format: item.format, start: 3999)
            let buffer = try await decoder.next()
            precondition(buffer.frameLength == 1 && buffer.floatChannelData?[0][0] == -1)
            precondition(buffer.floatChannelData?[1][0] == Float((1 << (bits - 1)) - 1) / Float(1 << (bits - 1)))
        }
        reject { _ = try library.copy(file, available: 43) }
        let link = root.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        reject { _ = try library.copy(link, available: Library.quota) }
        try Data(repeating: 0, count: 80).write(to: file)
        reject { _ = try library.copy(file, available: Library.quota) }
        try Data("{}".utf8).write(to: library.state)
        reject { _ = try library.restore() }
        reject { _ = try Library.Writer(library) }
        try FileManager.default.removeItem(at: library.state)
        let silent = wave(16, silent: true)
        try verifyAlbumImport(library, silent)
        try verifyCoverImport(library)
        try await verifyTitleEdits(root, silent)
        try await verifyLibraryNames(root, silent)
        try await verifyLiteralNames(root, silent)
        try await verifyRemoval(root, silent)
        try await verifySavedQueue(root, silent)
        try await verifySourcePlaylist(root, silent)
        try await verifyQueueCapacity(root, silent)
        let items = try ["Still Water", "Quiet Roads", "Last Light", "Cloud Study", "Night Window"].map { name in
            let url = root.appendingPathComponent(name + ".wav")
            try silent.write(to: url)
            return try library.copy(url, available: Library.quota)
        }
        let invalid = Snapshot(version: 1, tracks: items, order: [1, 6], index: 0, position: 0)
        reject { try Library.Writer(library).save(invalid) }
        let valid = Snapshot(version: 1, tracks: items, order: [1, 1, 2], index: 1, position: 0.25)
        try Library.Writer(library).save(valid)
        do {
            let output = TestOutput()
            let paused = try await Player.open(library, output: output)
            precondition(paused.enterListener() && !paused.enterListener())
            let old = ContinuousClock.now
            paused.apply(.play, receivedAt: old)
            paused.toggle()
            paused.next()
            paused.seek(0)
            paused.enqueue(items[0], play: true)
            paused.leaveListener()
            paused.apply(.play, receivedAt: old)
            precondition(paused.snapshot == valid && output.starts.isEmpty && !paused.visitingListener)
            precondition(paused.enterListener())
            let visit = ListenerVisit(paused)
            visit.choose("listen.example.invalid")
            visit.request()
            precondition(visit.selected == nil && !visit.busy && !visit.browsing)
            let unavailable = visit.access
            await unavailable.request()
            precondition(unavailable.host == nil && unavailable.take() == nil)
            visit.end()
            precondition(!paused.visitingListener && paused.snapshot == valid)
            precondition(paused.enterListener())
            visit.end()
            precondition(paused.visitingListener)
            paused.leaveListener()
        }
        do {
            let journal = PlaybackJournal.shared
            let probe = TestOutput()
            let trial = try await Player.open(library, output: probe)
            journal.start()
            trial.toggle()
            probe.callbacks[0](.started("SENSITIVE-OUTPUT-NAME"))
            probe.callbacks[0](.failed)
            let evidence = journal.snapshot()!
            precondition(evidence.records.map(\.stage) == [.resume, .start, .end])
            precondition(evidence.records.last?.result == .failed)
            let report = evidence.jsonLines()
            for marker in ["SENSITIVE-OUTPUT-NAME", items[0].title, root.path, items[0].id.uuidString] {
                precondition(!report.contains(marker))
            }
            journal.clear()
            probe.callbacks[0](.ended)
            precondition(journal.snapshot()!.records.isEmpty)
            journal.disable()
            while trial.writing { await Task.yield() }
        }
        do {
            // Do not yield until cancellation. Exercise the real output's
            // attempt binding before its asynchronous open can reach audio.
            let journal = PlaybackJournal.shared
            let output = Output()
            let trial = try await Player.open(library, output: output)
            trial.toggle()
            precondition(output.attempt == nil)
            journal.start(inProgress: trial.active)
            trial.attachCapture(for: UUID()) { preconditionFailure("Attached a stale queue token") }
            let former = output.attempt!
            journal.clear()
            precondition(output.attempt != nil && output.attempt != former)
            former.record(.engine, .failed)
            precondition(journal.snapshot()!.records.isEmpty)
            journal.disable()
            precondition(output.attempt == nil)
            journal.start(inProgress: trial.active)
            output.attempt?.record(.low, queued: 1)
            trial.pause()
            let rows = journal.snapshot()!.records
            precondition(rows.map(\.stage) == [.alreadyPlaying, .low, .pause])
            precondition(Set(rows.map(\.op)).count == 1 && output.attempt == nil)
            journal.disable()
            while trial.writing { await Task.yield() }
        }
        try await verifyExclusiveAccess(root)
        try await verifyAudioChanges(root, valid)
        try await verifyTeardown(root, valid)
        try await verifyCompletionEvidence(root, valid)
        let player = try await Player.open(library)
        precondition(player.phase == .paused && player.snapshot == valid)
        let current = player.entries[1].id
        player.move(current, to: 0)
        player.remove(current)
        player.move(current, to: -1)
        player.move(current, to: 3)
        precondition(player.current?.id == current && player.snapshot.index == 0 && player.entries.count == 3)
        player.remove(player.entries[1].id)
        precondition(player.snapshot.order == [1, 2])
        player.next()
        precondition(player.phase == .paused && player.current?.number == 2)
        player.seek(.infinity)
        precondition(player.position == 0)
        player.next()
        precondition(player.phase == .ended && player.current == nil)
        player.enqueue(items[0])
        player.select(player.entries[1].id)
        player.pause() // Cancel before any actor can deliver the first block.
        player.seek(0.15)
        while player.writing { await Task.yield() }
        let restored = try library.restore()
        precondition(player.phase == .paused && restored == player.snapshot)
        print("Native PCM16/24, import isolation, duplicate queue, cancellation and paused recovery passed.")
        if CommandLine.arguments.contains("--preview") {
            // The preview uses separate silent local files and display-only
            // sample tags. It is never part of the output test.
            let album = root.appendingPathComponent("demo.wav")
            var demo = wave(16, silent: true)
            demo.append(Data(count: 32000 * 123))
            withUnsafeBytes(of: UInt32(demo.count - 8).littleEndian) { demo.replaceSubrange(4..<8, with: $0) }
            withUnsafeBytes(of: UInt32(demo.count - 44).littleEndian) { demo.replaceSubrange(40..<44, with: $0) }
            try demo.write(to: album)
            let previewLibrary = Library(folder: root.appendingPathComponent("preview"))
            try FileManager.default.createDirectory(at: previewLibrary.folder, withIntermediateDirectories: false)
            let tracks = try items.enumerated().map { index, item in
                let libraryCopy = try previewLibrary.copy(album, available: Library.quota)
                return Track(id: libraryCopy.id, title: item.title, artist: index < 3 ? "Paper Glass" : "Ridge",
                      album: index < 3 ? "Inlet" : "Passing Through", format: libraryCopy.format,
                      bytes: libraryCopy.bytes)
            }
            let saved = Snapshot(version: 1, tracks: tracks, order: [1, 2, 2, 5, 3], index: 1, position: 42)
            try Library.Writer(previewLibrary).save(saved)
            let preview = try await Player.open(previewLibrary)
            try await capture(ListenerHome(player: preview), "shelf")
            try await capture(ListenerHome(player: preview), "listener-compact", 320, 570)
            try await capture(ListenerHome(player: preview).dynamicTypeSize(.accessibility5),
                              "listener-large", 320, 570)
            let picker = ListenerConnect(visit: ListenerVisit(preview), close: {})
            try await capture(picker, "listener-empty", 320, 570)
            try await capture(picker.dynamicTypeSize(.accessibility5), "listener-empty-large", 320, 570)
            let reconnect = ListenerShelf(player: ListenerPlayer(), reconnect: {},
                                         connectionMessage: "Disconnected. Your server is still paired.")
            try await capture(reconnect, "listener-reconnect", 320, 570)
            try await capture(reconnect.dynamicTypeSize(.accessibility5), "listener-reconnect-large", 320, 570)
            for paused in [false, true] {
                let page = paused ? "paused" : "results"
                let remote = try await ListenerStreamTests.preview(paused: paused)
                try await capture(ListenerShelf(player: remote), "listener-" + page, 320, 570)
                remote.stop()
                let enlarged = try await ListenerStreamTests.preview(paused: paused)
                try await capture(ListenerShelf(player: enlarged).dynamicTypeSize(.accessibility5),
                                  "listener-" + page + "-large", 320, 570)
                enlarged.stop()
            }
            try await capture(Shelf(player: preview, showQueue: true), "queue")
            try await capture(Shelf(player: preview).details(tracks[1]), "details")
            let editor = SavedTitleEditor(player: preview, track: tracks[1], done: {})
            try await capture(editor, "rename", 360, 480)
            try await capture(editor.dynamicTypeSize(.accessibility5), "rename-large", 360, 720)
            let removal = RemoveCopyConfirmation(player: preview, track: tracks[1], done: {})
            try await capture(removal, "remove", 360, 520)
            try await capture(removal.environment(\.font, .system(size: 26)), "remove-26", 360, 800)
            let unqueued = RemoveCopyConfirmation(player: preview, track: tracks[3], done: {})
            try await capture(unqueued, "remove-unqueued", 320, 570)
            try await capture(OfflineHelp(), "help", 320, 570)
            let icons = IconSystem(current: { "Amethyst" }, change: { _ in })
            let journal = PlaybackJournal()
            let reader = DiagnosticsTests.openPipe(journal)
            defer { close(reader) }
            journal.start()
            let source = UUID()
            journal.offerTiming(for: source)
            let play = journal.begin()!
            journal.add(play, .probe, .ok)
            journal.add(play, .firstByte, .ok, duration: 48,
                        split: RangeSplit(wait: 48_250, arrival: 48_018, server: 45_210))
            journal.add(play, .first, .ok)
            journal.add(play, .start, .ok, queued: 4)
            journal.add(play, .progress, .ok, queued: 3)
            journal.add(play, .low, .ok, queued: 1)
            journal.add(play, .empty, .failed, queued: 0)
            journal.add(play, .refill, .pending)
            journal.add(play, .end, .failed)
            try await capture(DiagnosticsView(journal: journal), "diagnostics", 390, 820)
            journal.grantLive()
            journal.allowTiming(for: source)
            try await capture(DiagnosticsView(journal: journal), "diagnostics-desktop", 720, 720)
            try await capture(DiagnosticsView(journal: journal).dynamicTypeSize(.accessibility5), "diagnostics-large", 320, 1300)
            journal.disable()
            let settings = AppSettings(icons: icons)
            try await capture(settings, "settings", 390, 700)
            try await capture(settings.dynamicTypeSize(.accessibility5), "settings-large", 320, 1600)
            try await capture(Shelf(player: preview, icons: icons, connect: {}), "shelf-settings", 390, 700)
            try await capture(Shelf(player: preview, icons: icons, connect: {}), "shelf-settings-small", 320, 570)
            try await capture(Shelf(player: preview), "compact", 320, 570)
            try await capture(Shelf(player: preview).dynamicTypeSize(.accessibility2), "accessible", 320, 570)
            try await capture(Shelf(player: preview, showQueue: true).dynamicTypeSize(.accessibility5),
                              "accessible-queue", 320, 570)
        }
        if CommandLine.arguments.contains("--unavailable") {
            player.select(player.entries.last!.id)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                if player.phase == .unavailable { break }
            }
            guard player.phase == .unavailable else { throw LocalError.output }
            print("Missing system audio rejected safely.")
        }
        if CommandLine.arguments.contains("--output") {
            try await ListenerStreamTests.outputAdmission()
            let journal = PlaybackJournal.shared
            journal.start()
            defer { journal.disable() }
            // The three silent occurrences are A-B-A. Reorder to B-A-A,
            // start the second, pause in flight, seek and resume.
            player.move(player.entries[1].id, to: 0)
            let first = player.entries[1], next = player.entries[2]
            precondition(first.track == next.track && first.id != next.id)
            player.select(first.id)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(20))
                if player.phase != .preparing { break }
            }
            guard player.phase == .playing else { throw LocalError.output }
            player.pause()
            player.seek(0.1)
            try await Task.sleep(for: .milliseconds(100))
            guard player.phase == .paused, player.current == first else { throw LocalError.output }
            player.toggle()
            var observedNext = false
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                if player.current == next && player.phase == .playing { observedNext = true }
                if player.phase == .ended { break }
            }
            guard player.phase == .ended, observedNext else { throw LocalError.output }
            let events = journal.snapshot()!.records
            precondition([PlaybackStage.first, .progress, .drain, .end].allSatisfy(events.map(\.stage).contains))
            precondition(!events.contains { $0.result.failed })
            print("AVAudioPlayerNode played two silent occurrences across a pause and seek.")
        }
        var costs: [Double] = []
        let start = ContinuousClock.now
        var seed: UInt64 = 357
        for _ in 0..<1000 {
            seed = (seed &* 48271) % 2147483647
            let before = ContinuousClock.now
            let index = Int(seed) % player.entries.count
            let id = player.entries[index].id
            switch seed % 4 {
            case 0: player.enqueue(items[index % items.count])
            case 1: player.move(id, to: Int(seed / 4) % player.entries.count)
            case 2: if player.entries.count > 1 { player.remove(id) }
            default: player.seek(Double(seed % 100) / 100)
            }
            try player.snapshot.validate()
            let elapsed = before.duration(to: .now).components
            costs.append(Double(elapsed.seconds) * 1e6 + Double(elapsed.attoseconds) / 1e12)
        }
        while player.writing { await Task.yield() }
        let latest = try library.restore()
        precondition(latest == player.snapshot)
        costs.sort()
        print("1000 seeded queue edits/seeks with validation in \(start.duration(to: .now)).")
        print("Model operation µs, p50 \(costs[499]), p95 \(costs[949]), worst \(costs[999]).")
    }

    private static func verifyRestartRecords(_ root: URL) throws {
        let folder = root.appendingPathComponent("offline")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func fresh() -> OfflineRun { OfflineRun(caches: folder, id: UUID()) }
        func stage() throws -> OfflineRun {
            let run = fresh()
            let result = try run.run(resuming: false)
            precondition(result == "staged")
            return run
        }
        let first = try stage()
        reject { _ = try fresh().run(resuming: true) }
        reject { _ = try first.run(resuming: true) }

        let old = try stage()
        let next = fresh()
        let header = "MPX synthetic offline trial v1 phase=stage run=\(next.id.uuidString)\n"
        try Data((header + "status=started\n").utf8).write(to: next.report, options: .atomic)
        reject { _ = try old.run(resuming: true) }

        // Complete frame files without the successful atomic stage report.
        try FileManager.default.createDirectory(at: next.root, withIntermediateDirectories: false)
        print(try TransferChecks.begin(in: next.root))
        for status in ["started", "failed"] {
            try Data((header + "status=\(status)\n").utf8).write(to: next.report, options: .atomic)
            reject { _ = try next.run(resuming: true) }
        }
        let valid = try stage()
        let resumed = try valid.run(resuming: true)
        precondition(resumed == "pass")
        print(try String(contentsOf: valid.report, encoding: .utf8).split(separator: "\n")[1])
        reject { _ = try valid.run(resuming: true) }
        reject { _ = try valid.run(resuming: false) }
        print("Restart rejects a different run, interrupted records, failure and replay.")
    }

    private static func verifySeekInput() throws {
        var input = SeekInput()
        // Two queue occurrences of the same track use different IDs.
        let first: UInt64 = 71, repeatID: UInt64 = 72
        func seek(_ action: SeekInput.Action, for id: UInt64 = 71,
                  current: UInt64? = 71, at cursor: Double = 20) -> Double? {
            input.target(action, occurrence: id, current: current, position: cursor, lastFrame: 59.875)
        }
        precondition(seek(.value(7)) == 7 && input.preview == nil)
        precondition(seek(.value(.nan)) == nil)
        precondition(seek(.forward) == 30 && seek(.backward) == 10)
        precondition(seek(.backward, at: 4) == 0 && seek(.forward, at: 58) == 59.875)
        precondition(seek(.begin) == nil && seek(.value(32)) == nil && input.preview == 32)
        precondition(seek(.forward) == nil && seek(.value(34)) == nil)
        precondition(seek(.end) == 34 && seek(.end) == nil && input.preview == nil)
        precondition(seek(.begin) == nil && seek(.value(37)) == nil)
        precondition(seek(.end, current: repeatID) == nil && input.preview == nil)
        precondition(seek(.value(42), current: repeatID) == nil)
        precondition(seek(.backward, current: nil) == nil)
        precondition(seek(.begin, for: repeatID, current: repeatID) == nil)
        precondition(seek(.value(19), for: repeatID, current: repeatID) == nil)
        precondition(seek(.end, for: first, current: repeatID) == nil)
        precondition(seek(.end, for: repeatID, current: repeatID) == 19)
        for (rate, frames) in [(48000, 480000), (44100, 33 * 44100), (48000, 1), (192000, 2)] {
            let data = Data("{\"frames\":\(frames),\"rate\":\(rate),\"channels\":2,\"bits\":16}".utf8)
            let format = try JSONDecoder().decode(Format.self, from: data)
            let end = input.target(.forward, occurrence: first, current: first,
                                   position: max(0, format.seconds - 10), lastFrame: format.lastFrameSeconds)!
            precondition(end >= 0 && end < format.seconds)
            precondition(format.startFrame(at: end) == UInt64(frames - 1))
            precondition(format.startFrame(at: 0) == 0)
        }
        print("Direct seek, ten-second steps, single drag commit and duplicate occurrence cancellation passed.")
    }

    private static func verifyCompletionEvidence(_ root: URL, _ saved: Snapshot) async throws {
        for skipped in [-1, 0, 1] {
            let folder = root.appendingPathComponent("completion-\(skipped)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let library = Library(folder: folder)
            try Library.Writer(library).save(saved)
            let output = TestOutput()
            let meter = MeasuredOutput(output)
            let player = try await Player.open(library, output: meter)
            output.canSample = true
            let wanted: [MeasuredOutput.Event] = [.requested(16, 0.25), .started, .ended,
                                                 .requested(16, 0), .started, .ended]
            player.toggle()
            for index in 0..<2 {
                output.callbacks[index](.started("Synthetic"))
                output.cursor = 0.4 // Past the three-quarter progress check.
                player.sample()
                if index == skipped { player.apply(.next, receivedAt: .now) }
                else { output.callbacks[index](.ended) }
            }
            precondition(player.phase == .ended && meter.matches(wanted) == (skipped < 0))
            while player.writing { await Task.yield() }
        }
        print("Skipped occurrences do not qualify as natural completions.")
    }

    private static func chunk(_ name: String, _ bytes: [UInt8]) -> [UInt8] {
        var result = Array(name.utf8)
        withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { result += $0 }
        result += bytes
        if !bytes.count.isMultiple(of: 2) { result.append(0) }
        return result
    }

    private static func verifyCoverImport(_ library: Library) throws {
        // A generated 2:1 cover must survive import at half size.
        let png = NSMutableData()
        guard let context = CGContext(data: nil, width: 768, height: 384, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGImageDestinationCreateWithData(png as CFMutableData, "public.png" as CFString, 1, nil)
            else { throw LocalError.file }
        context.setFillColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 768, height: 384))
        guard let image = context.makeImage() else { throw LocalError.file }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw LocalError.file }
        let picture = png as Data
        func pictureFrame(_ bytes: Data, type: String = "image/png") -> [UInt8] {
            let body = Array(("\0" + type + "\0").utf8) + [3, 0] + Array(bytes)
            var frame = Array("APIC".utf8)
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame += $0 }
            return frame + [0, 0] + body
        }
        let frame = pictureFrame(picture)
        func tag(_ bytes: [UInt8]) -> [UInt8] {
            // The v2.3 tag size uses seven bits per byte. The frame size uses eight.
            let size = [21, 14, 7, 0].map { UInt8((bytes.count >> $0) & 127) }
            return Array("ID3".utf8) + [3, 0, 0] + size + bytes
        }
        let file = library.folder.appendingPathComponent("artwork.wav")
        let pcm = wave(16)
        func check(_ chunks: [UInt8], expected: Data? = nil) throws {
            var input = pcm
            input.append(contentsOf: chunks)
            withUnsafeBytes(of: UInt32(input.count - 8).littleEndian) { input.replaceSubrange(4..<8, with: $0) }
            try input.write(to: file)
            let track = try library.copy(file, available: Library.quota)
            let path = library.file(track.id)
            let source = try Data(contentsOf: file), copy = try Data(contentsOf: path)
            precondition(source == input && copy == input && track.format.frames == 4000)
            let handle = mpx_wave_open(path.path)
            precondition(handle != 0)
            defer { mpx_wave_close(handle) }
            var samples = [UInt8](repeating: 0, count: 4001 * 4)
            let frames = samples.withUnsafeMutableBufferPointer {
                mpx_wave_read(handle, $0.baseAddress, UInt32($0.count))
            }
            precondition(frames == 4000 && samples.prefix(4000 * 4).elementsEqual(pcm.dropFirst(44)))
            let thumbnail = library.thumbnail(track.id)
            let saved = FileManager.default.fileExists(atPath: library.cover(track.id).path)
            if expected != nil {
                precondition(saved && thumbnail?.width == 384 && thumbnail?.height == 192, "Missing embedded front cover")
            } else {
                precondition(!saved && thumbnail == nil, "Invalid image left a saved cover")
            }
            var audio: AudioFileID?
            guard AudioFileOpenURL(path as CFURL, .readPermission, kAudioFileWAVEType, &audio) == noErr,
                  let audio else { throw LocalError.file }
            defer { AudioFileClose(audio) }
            precondition(WaveCover.read(audio) == expected)
        }
        let valid = tag(frame)
        let lower = chunk("id3 ", valid), upper = chunk("ID3 ", valid)
        try check(lower, expected: picture)
        try check(upper, expected: picture)
        try check(lower + upper)
        try check(lower + lower)
        try check(chunk("id3 ", tag(frame + frame)))
        var invalid = valid
        invalid[6] |= 0x80
        try check(chunk("id3 ", invalid))
        try check(chunk("id3 ", tag(Array(frame.dropLast()))))
        // Intact tag and frame around an incomplete or damaged image.
        var damaged = picture
        damaged[damaged.count / 2] ^= 4
        for image in [picture.prefix(picture.count / 2), picture.dropLast(12),
                      picture.dropLast(), picture + Data([0]), damaged] {
            try check(chunk("id3 ", tag(pictureFrame(image))))
        }
        try check(chunk("id3 ", tag(pictureFrame(Data("no-url".utf8), type: "-->"))))
        try check(chunk("id3 ", tag(pictureFrame(Data([255, 216, 255]), type: "image/jpeg"))))
        // One RGB pixel with a missing Adler byte but correct PNG chunk CRCs.
        let incompleteStream = Data([
            137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,1,0,0,0,1,
            8,2,0,0,0,144,119,83,222,0,0,0,11,73,68,65,84,120,156,99,8,117,
            237,4,0,2,22,1,204,69,67,120,0,0,0,0,73,69,78,68,174,66,96,130
        ])
        try check(chunk("id3 ", tag(pictureFrame(incompleteStream))))
        var oversized = frame
        oversized += [UInt8](repeating: 0, count: 4_194_305 - 10 - frame.count)
        try check(chunk("id3 ", tag(oversized)))
        print("WAVE front covers, duplicate tags and frames, malformed sizes, byte limit and unchanged PCM passed.")
    }

    private static func verifyAlbumImport(_ library: Library, _ pcm: Data) throws {
        let info = Array("INFO".utf8)
        let title = chunk("INAM", Array("Synthetic name\0".utf8))
        let artist = chunk("IART", Array("Paper Glass\0".utf8))
        let album = chunk("IPRD", Array("Inlet\0".utf8))
        let complete = info + title + artist + album
        let file = library.folder.appendingPathComponent("tagged.wav")
        var input = pcm
        input.insert(contentsOf: chunk("LIST", complete), at: 36)
        withUnsafeBytes(of: UInt32(input.count - 8).littleEndian) { input.replaceSubrange(4..<8, with: $0) }
        try input.write(to: file)
        let track = try library.copy(file, available: Library.quota)
        let copy = try Data(contentsOf: library.file(track.id))
        let original = try Data(contentsOf: file)
        precondition(copy == input && original == input && track.format.frames == 4000)
        precondition(track.title == "Synthetic name" && track.artist == "Paper Glass")
        precondition(track.album == "Inlet" && track.matches("inlet"), "Missing LIST/INFO album")

        // A second LIST is ambiguous even if the first one looks valid.
        input.insert(contentsOf: chunk("LIST", complete), at: 36)
        withUnsafeBytes(of: UInt32(input.count - 8).littleEndian) { input.replaceSubrange(4..<8, with: $0) }
        try input.write(to: file)
        var audio: AudioFileID?
        guard AudioFileOpenURL(file as CFURL, .readPermission, kAudioFileWAVEType, &audio) == noErr,
              let audio else { throw LocalError.file }
        defer { AudioFileClose(audio) }
        precondition(WaveAlbum.read(audio) == nil)

        for end in 0..<complete.count {
            precondition(WaveAlbum.parse(Array(complete.prefix(end))) == nil)
        }
        let odd = info + chunk("IPRD", Array("Blue\0".utf8))
        precondition(WaveAlbum.parse(odd) == "Blue")
        for bad in [Array(odd.dropLast()), Array(odd.dropLast()) + [1], Array("adtl".utf8) + album,
                    complete + album, complete + [1], info + chunk("IPRD", [0xff, 0]),
                    info + chunk("IPRD", [65, 0, 66, 0]), info + chunk("IPRD", [65]),
                    info + chunk("IPRD", [0]), info + chunk("IPRD", []),
                    info + Array("IPRD".utf8) + [255, 255, 255, 255],
                    info + chunk("IPRD", Array(repeating: 65, count: 121) + [0]),
                    complete + Array(repeating: 0, count: 65_536)] {
            precondition(WaveAlbum.parse(bad) == nil)
        }
        print("WAVE album import, source preservation, truncation, ambiguity and tag bounds passed.")
    }

    private static func verifyLibraryNames(_ root: URL, _ silent: Data) async throws {
        let library = Library(folder: root.appendingPathComponent("labels"))
        try FileManager.default.createDirectory(at: library.folder, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("Quiet.wav")
        try silent.write(to: file)
        let tracks = try (0..<4).map { index in
            let copy = try library.copy(file, available: Library.quota)
            return Track(id: copy.id, title: index == 0 ? "Solo" : "Quiet",
                         artist: index == 3 ? "Ridge" : "Inlet", album: "Fog",
                         format: copy.format, bytes: copy.bytes)
        }
        try Library.Writer(library).save(Snapshot(version: 1, tracks: tracks, order: [],
                                                 index: nil, position: 0))
        let player = try await Player.open(library, output: TestOutput())
        precondition(player.libraryName(tracks[0]) == "Solo")
        precondition(player.tracks.map { player.libraryName($0) } ==
                     ["Solo", "Quiet, library item 2", "Quiet, library item 3", "Quiet, library item 4"])
        let filtered = player.catalog.filter("Ridge")
        precondition(filtered.count == 1 && player.libraryName(filtered[0]) == "Quiet, library item 4")
        let removed = await player.removeCopy(tracks[0])
        precondition(removed && player.libraryName(tracks[3]) == "Quiet, library item 3")
        player.enqueue(tracks[2])
        player.enqueue(tracks[1], play: true)
        player.pause()
        while player.writing { await Task.yield() }
        precondition(player.current?.track == tracks[1] && player.entries.map(\.track) == [tracks[2], tracks[1]])
        print("PASS library action labels after restore, filtering, removal and selection")
    }

    private static func verifyLiteralNames(_ root: URL, _ silent: Data) async throws {
        let library = Library(folder: root.appendingPathComponent("literal-labels"))
        try FileManager.default.createDirectory(at: library.folder, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("Literal.wav")
        try silent.write(to: file)
        let sample = try library.copy(file, available: Library.quota)
        let literal = "Quiet, library item 2"
        let titles = ["Quiet", "Quiet", literal] + (2...498).map { "\(literal), label \($0)" }
        let tracks = try titles.enumerated().map { index, title in
            let id = index == 0 ? sample.id : UUID()
            if index != 0 { try silent.write(to: library.file(id)) }
            return Track(id: id, title: title, artist: index == 1 ? "Ridge" : nil, album: nil,
                         format: sample.format, bytes: sample.bytes)
        }
        let saved = Snapshot(version: 1, tracks: tracks, order: [2, 3, 2], index: 2, position: 0.25)
        try Library.Writer(library).save(saved)
        let player = try await Player.open(library, output: TestOutput())
        let names = tracks.map { player.libraryName($0) }
        precondition(names.count == 500 && Set(names).count == 500)
        precondition(names[0] == "Quiet, library item 1" && names[1] == "\(literal), label 499")
        precondition(names.dropFirst(2) == titles.dropFirst(2))
        let filter = player.catalog.filter("Ridge")
        precondition(filter == [tracks[1]] && player.libraryName(filter[0]) == names[1])
        precondition(player.snapshot == saved && player.phase == .paused && player.current?.track == tracks[1])
        precondition(player.rename(tracks[2], to: "Wind"))
        while player.writing { await Task.yield() }
        precondition(!player.saveFailed && player.libraryName(tracks[1]) == literal)
        precondition(player.snapshot.index == 2 && player.position == 0.25 && player.entries[2].track == tracks[1])
        print("PASS 500 distinct library labels, literal title recovery, filtering and paused repeat")
    }

    private static func verifyTitleEdits(_ root: URL, _ silent: Data) async throws {
        let files = FileManager.default
        let library = Library(folder: root.appendingPathComponent("titles"))
        try files.createDirectory(at: library.folder, withIntermediateDirectories: false)
        let source = library.folder.appendingPathComponent("Quiet Harbor.wav")
        try silent.write(to: source)
        let limit = String(repeating: "猫", count: 170) + "ab" // 512 UTF-8 bytes
        let saved: Snapshot
        do {
            let player = try await Player.open(library, output: TestOutput())
            await player.add([source, source])
            precondition(player.tracks.count == 2)
            let a = player.tracks[0], b = player.tracks[1]
            precondition(a.id != b.id && player.catalog.filter("Harbor") == [a, b])
            precondition(player.libraryName(a) == "Quiet Harbor, library item 1")
            precondition(player.libraryName(b) == "Quiet Harbor, library item 2")
            player.enqueue(a)
            player.enqueue(b)
            player.enqueue(a, play: true)
            player.pause()
            player.seek(0.25)
            while player.writing { await Task.yield() }
            let ids = player.entries.map(\.id)
            let before = player.snapshot
            for invalid in ["", "  ", " Quiet Harbor ", "a\0b", "a\tb", "a\nb", "a\u{2028}b", limit + "x"] {
                precondition(!player.rename(a, to: invalid))
            }
            precondition(!player.writing && player.snapshot == before)
            precondition(player.rename(a, to: "  Silver Orchard  "))
            precondition(!player.rename(a, to: "Stale edit"))
            let edited = Track(id: a.id, title: "Silver Orchard", artist: a.artist,
                               album: a.album, format: a.format, bytes: a.bytes)
            precondition(player.catalog.filter("Harbor") == [b] && player.catalog.filter("Orchard") == [edited])
            precondition(player.libraryName(edited) == edited.title && player.libraryName(b) == b.title)
            precondition(player.entries.map(\.id) == ids && player.entries.map(\.track) == [edited, b, edited])
            precondition(player.phase == .paused && player.current == player.entries[2])
            saved = Snapshot(version: 1, tracks: [edited, b], order: [1, 2, 1], index: 2, position: 0.25)
            while player.writing { await Task.yield() }
            precondition(!player.saveFailed && player.snapshot == saved)
        }

        let output = TestOutput()
        let player = try await Player.open(library, output: output)
        precondition(player.phase == .paused && player.snapshot == saved)
        let selected = player.entries[2].id
        player.toggle()
        output.callbacks[0](.started("Synthetic"))
        output.canSample = true
        output.cursor = 0.375
        player.sample()
        while player.writing { await Task.yield() }

        // Block just this temporary checkpoint, then retry without restarting audio.
        let backup = library.folder.appendingPathComponent("prior.json")
        try files.moveItem(at: library.state, to: backup)
        try files.createDirectory(at: library.state, withIntermediateDirectories: false)
        precondition(player.rename(saved.tracks[0], to: limit))
        while player.writing { await Task.yield() }
        precondition(player.saveFailed && player.current?.track.title == limit)
        try files.removeItem(at: library.state)
        try files.moveItem(at: backup, to: library.state)
        let prior = try library.restore()
        precondition(prior == saved)
        player.checkpoint()
        while player.writing { await Task.yield() }
        let disk = try library.restore()
        precondition(!player.saveFailed && disk == player.snapshot && disk?.tracks[0].title == limit)
        precondition(player.phase == .playing && player.route == "Synthetic" && player.position == 0.375)
        precondition(player.current?.id == selected && output.starts == [0.25] && output.stops.isEmpty)
        output.callbacks[0](.ended)
        precondition(player.phase == .ended)
        while player.writing { await Task.yield() }
        for url in [source] + saved.tracks.map({ library.file($0.id) }) {
            let bytes = try Data(contentsOf: url)
            precondition(bytes == silent)
        }
        print("Title edits preserve both WAV copies, duplicate selection, search, playback and checkpoint retry.")
    }

    // Measure end-to-end work, including hashing and replacing both files.
    // Copy creation is setup and excluded. Use distinct local identities.
    private static func verifyQueueCapacity(_ root: URL, _ silent: Data) async throws {
        for count in [2, 500] {
            let library = Library(folder: root.appendingPathComponent("capacity-\(count)"))
            try FileManager.default.createDirectory(at: library.folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let source = root.appendingPathComponent("Capacity.wav")
            try silent.write(to: source)
            let original = try library.copy(source, available: Library.quota)
            var copies = [original]
            for _ in 1..<count {
                let id = UUID()
                try silent.write(to: library.file(id))
                copies.append(Track(id: id, title: "Repeat", artist: nil, album: nil,
                                    format: original.format, bytes: original.bytes))
            }
            let snapshot = Snapshot(version: 1, tracks: copies, order: (1...count).map(UInt64.init),
                                    index: count - 1, position: original.format.lastFrameSeconds)
            try Library.Writer(library).save(snapshot)
            let player = try await Player.open(library, output: TestOutput())
            let start = ContinuousClock.now
            let saved = await player.saveQueue(player.queueRequest)
            let middle = ContinuousClock.now
            precondition(saved)
            let restored = await player.restoreQueue(player.queueRequest)
            let end = ContinuousClock.now
            precondition(restored && player.snapshot == snapshot && player.phase == .paused)
            let record = try Data(contentsOf: library.queueFile(false))
            print("Native queue copies=\(count) checked=\(count * silent.count) record=\(record.count) " +
                  "save=\(start.duration(to: middle)) restore=\(middle.duration(to: end))")

            // Reuse the same MPXP and verified files to compare the two
            // storage paths, including encoding the UUID map and disk I/O.
            let binding = SourcePlaylist(server: 1, library: "local", id: "saved-queue", revision: 0,
                                         digest: Data(SHA256.hash(data: record)),
                                         copies: copies.map { .init(id: $0.id.uuidString, uuid: $0.id) }
                                            .sorted { $0.id < $1.id })
            let t0 = ContinuousClock.now
            let stored = await player.saveSourcePlaylist(player.queueRequest, binding, record: record, replacing: nil)
            let t1 = ContinuousClock.now
            let replayed = await player.restoreSourcePlaylist(player.queueRequest, binding)
            let t2 = ContinuousClock.now
            precondition(stored && replayed && player.snapshot == snapshot && player.phase == .paused)
            let envelope = try Data(contentsOf: library.sourceQueue)
            print("Source playlist copies=\(count) bytes=\(envelope.count) " +
                  "save=\(t0.duration(to: t1)) restore=\(t1.duration(to: t2))")
        }
    }

    private static func verifySavedQueue(_ root: URL, _ silent: Data) async throws {
        let files = FileManager.default
        let library = Library(folder: root.appendingPathComponent("saved-queue"))
        try files.createDirectory(at: library.folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let source = root.appendingPathComponent("Queue fixture.wav")
        try silent.write(to: source)
        func settle(_ player: Player) async {
            while player.writing { await Task.yield() }
            precondition(!player.saveFailed)
        }
        func restore(_ player: Player, succeeds: Bool) async throws {
            let before = player.snapshot
            let ids = player.entries.map(\.id)
            let ok = await player.restoreQueue(player.queueRequest)
            let disk = try library.restore()
            precondition(ok == succeeds && disk == player.snapshot && !player.editingBlocked)
            if !ok { precondition(player.snapshot == before && player.entries.map(\.id) == ids) }
        }

        // The source and both referenced copies are byte-identical.
        do {
            let sampling = TestOutput()
            let player = try await Player.open(library, output: sampling)
            let empty = await player.restoreQueue(player.queueRequest)
            let session = try library.restore()
            precondition(!empty && session == nil && player.entries.isEmpty && sampling.starts.isEmpty)
            precondition(player.notice == "No saved queue. Add songs, then choose Save Queue.")
            await player.add([source, source, source])
            let a = player.tracks[1], b = player.tracks[2]
            player.enqueue(a)
            player.enqueue(b)
            await settle(player)
            try await restore(player, succeeds: false)
            precondition(player.notice == "No saved queue. Choose Save Queue to keep this one.")
            precondition(sampling.starts.isEmpty)
            player.enqueue(a, play: true)
            await settle(player)
            let active = await player.saveQueue(player.queueRequest)
            precondition(!active)
            sampling.callbacks[0](.started("Synthetic"))
            sampling.canSample = true
            sampling.cursor = 1001.0 / 8000.0
            player.pause()
            precondition(a.format.startFrame(at: player.position) == 1001)
            precondition(a.format.startFrame(at: 1000.99 / 8000) == 1000)
            precondition(UInt64(Format.time(frame: 7680, rate: 44100) * 44100) == 7680)
            await settle(player)
            let request = player.queueRequest
            let saved = await player.saveQueue(request)
            let replay = await player.saveQueue(request)
            precondition(saved && !replay)
            let old = player.queueRequest
            player.move(player.entries[2].id, to: 0)
            precondition(player.writing && !player.canChangeQueue)
            await settle(player)
            let stale = await player.restoreQueue(old)
            precondition(!stale && player.snapshot.index == 0)

            // A failed replacement cannot disturb the active slot.
            let blocked = library.queueFile(true)
            try files.createDirectory(at: blocked, withIntermediateDirectories: false)
            let replaced = await player.saveQueue(player.queueRequest)
            precondition(!replaced)
            try files.removeItem(at: blocked)
            let removed = await player.removeCopy(player.tracks[0])
            precondition(removed && player.snapshot.order == [1, 1, 2])
            precondition(player.rename(a, to: "Current name"))
            await settle(player)
        }
        let output = TestOutput()
        let player = try await Player.open(library, output: output)
        let old = player.entries.map(\.id)
        let command = ContinuousClock.now
        let record = library.queueFile(false)
        let bytes = try Data(contentsOf: record)
        let selector = try Data(contentsOf: library.queueIndex)
        try Data(selector.dropLast()).write(to: library.queueIndex, options: .atomic)
        try await restore(player, succeeds: false)
        precondition(player.notice?.hasPrefix("Could not restore the queue.") == true)
        try selector.write(to: library.queueIndex, options: .atomic)
        try Data(bytes.dropLast()).write(to: record, options: .atomic)
        try await restore(player, succeeds: false)
        precondition(player.notice?.hasPrefix("Could not restore the queue.") == true)
        try bytes.write(to: record, options: .atomic)
        let wav = library.file(player.tracks[1].id)
        var altered = silent
        altered[altered.count - 1] = 1
        try altered.write(to: wav, options: .atomic)
        try await restore(player, succeeds: false)
        precondition(player.notice?.hasPrefix("Could not restore the queue.") == true)
        try silent.write(to: wav, options: .atomic)
        try await restore(player, succeeds: true)
        precondition(player.snapshot.order == [1, 2, 1] && player.snapshot.index == 2)
        precondition(player.phase == .paused && player.position == Format.time(frame: 1001, rate: 8000) &&
                     player.current?.track.title == "Current name")
        precondition(Set(old).isDisjoint(with: player.entries.map(\.id)))
        let restored = player.snapshot
        player.select(old[0])
        player.remove(old[1])
        player.move(old[2], to: 0)
        player.apply(.play, receivedAt: command)
        precondition(output.starts.isEmpty && player.snapshot == restored && !player.writing)
        player.toggle()
        player.pause()
        await settle(player)
        try await restore(player, succeeds: true)
        output.callbacks[0](.ended)
        precondition(output.starts.count == 1 && player.tracks[0].format.startFrame(at: output.starts[0]) == 1001 &&
                     player.phase == .paused && player.snapshot == restored)

        let removed = await player.removeCopy(player.tracks[0])
        precondition(removed && player.snapshot.index == nil && player.snapshot.order == [1])
        try await restore(player, succeeds: false)
        precondition(player.notice == "A saved copy is missing. Choose Save Queue to replace the saved list.")
        let saved = await player.saveQueue(player.queueRequest)
        precondition(saved)
        player.enqueue(player.tracks[0])
        await settle(player)
        try await restore(player, succeeds: true)
        precondition(player.phase == .ready && player.current == nil && player.snapshot.order == [1])
        let original = try Data(contentsOf: source), surviving = try Data(contentsOf: wav)
        precondition(original == silent && surviving == silent)
        // A later missing ID must be found even if an earlier WAV cannot
        // be opened. An identical new import must not satisfy the old ID.
        await player.add([source])
        player.enqueue(player.tracks[1])
        await settle(player)
        let pair = await player.saveQueue(player.queueRequest)
        precondition(pair)
        let absent = await player.removeCopy(player.tracks[1])
        precondition(absent)
        let moved = library.folder.appendingPathComponent("withheld.wav")
        try files.moveItem(at: wav, to: moved)
        try await restore(player, succeeds: false)
        precondition(player.notice == "A saved copy is missing. Choose Save Queue to replace the saved list.")
        try files.moveItem(at: moved, to: wav)
        await player.add([source])
        await settle(player)
        try await restore(player, succeeds: false)
        precondition(player.notice == "A saved copy is missing. Choose Save Queue to replace the saved list.")
        player.remove(player.entries[0].id)
        await settle(player)
        try await restore(player, succeeds: false)
        precondition(player.notice == "A saved copy is missing. Add songs, then choose Save Queue to replace the saved list.")
        precondition(output.starts.count == 1)
        print("Saved queue replacement, duplicate resume, file checks, stale actions and UUID remapping passed.")
    }

    private static func verifySourcePlaylist(_ root: URL, _ silent: Data) async throws {
        let library = Library(folder: root.appendingPathComponent("source-playlist"))
        try FileManager.default.createDirectory(at: library.folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = root.appendingPathComponent("Offline.wav")
        try silent.write(to: file)

        // MPXP v1, server 7, library laKe, playlist mix, revision 9.
        // A and B have identical bytes. Only the independent binding can
        // detect an exchange of their local UUIDs.
        let hash = SHA256.hash(data: silent).map { String(format: "%02x", $0) }.joined()
        func fixture(frame: UInt64) -> Data {
            var record = Data("MPXP\u{1}".utf8)
            func put<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { record.append(contentsOf: $0) }
            }
            put(UInt64(7))
            record.append(contentsOf: "\u{4}laKe\u{3}mix\u{3}\0Mix".utf8)
            put(UInt64(9))
            record.append(1)
            put(UInt16(2))
            put(frame)
            put(UInt16(2))
            for id in ["A", "B"] {
                record.append(contentsOf: ("\u{1}" + id + hash).utf8)
                put(UInt64(silent.count))
            }
            for value in [UInt16(3), 0, 1, 0] { put(value) }
            return record
        }

        let prior = fixture(frame: 1000), record = fixture(frame: 1001)
        let source: SourcePlaylist
        let localBytes: Data, sourceBytes: Data
        do {
            let player = try await Player.open(library, output: TestOutput())
            await player.add([file, file, file])
            let a = player.tracks[1], b = player.tracks[2]
            source = SourcePlaylist(server: 7, library: "laKe", id: "mix", revision: 9,
                                    digest: Data(SHA256.hash(data: record)),
                                    copies: [.init(id: "A", uuid: a.id), .init(id: "B", uuid: b.id)])
            player.enqueue(b)
            while player.writing { await Task.yield() }
            let local = await player.saveQueue(player.queueRequest)
            precondition(local)
            localBytes = try Data(contentsOf: library.queueFile(false))
            var old = source
            old.digest = Data(SHA256.hash(data: prior))
            let first = await player.saveSourcePlaylist(player.queueRequest, old, record: prior, replacing: nil)
            let conflict = await player.saveSourcePlaylist(player.queueRequest, source, record: record, replacing: source)
            precondition(first && !conflict)
            var alias = old
            alias.library = "la\u{212A}e"
            precondition(alias == old)
            let invalid = await player.saveSourcePlaylist(player.queueRequest, source, record: record, replacing: alias)
            precondition(!invalid)
            let token = player.queueRequest
            let saved = await player.saveSourcePlaylist(token, source, record: record, replacing: old)
            let stale = await player.restoreSourcePlaylist(token, source)
            precondition(saved && !stale && player.snapshot.order == [3])
            sourceBytes = try Data(contentsOf: library.sourceQueue)
            // The old bytes are valid and the revision did not change. Only
            // the independent digest distinguishes the two frame positions.
            let rollback = await player.saveSourcePlaylist(player.queueRequest, source, record: prior, replacing: source)
            let failed = await player.saveSourcePlaylist(player.queueRequest, source,
                                                         record: record.dropLast(), replacing: source)
            let retained = try Data(contentsOf: library.sourceQueue)
            precondition(!rollback && !failed && retained == sourceBytes)
            let removed = await player.removeCopy(player.tracks[0])
            precondition(removed && player.rename(a, to: "Edited locally"))
            while player.writing { await Task.yield() }
        }

        do {
            let output = TestOutput()
            let player = try await Player.open(library, output: output)
            precondition(player.snapshot.order == [2])
            func refuse(_ change: (inout SourcePlaylist) -> Void = { _ in }) async throws {
                var candidate = source
                change(&candidate)
                let before = player.snapshot, ids = player.entries.map(\.id)
                let ok = await player.restoreSourcePlaylist(player.queueRequest, candidate)
                let disk = try library.restore()
                precondition(!ok && !player.editingBlocked && player.entries.map(\.id) == ids)
                precondition(player.snapshot == before && disk == before && output.starts.isEmpty)
            }
            try await refuse {
                $0.copies[0].uuid = source.copies[1].uuid
                $0.copies[1].uuid = source.copies[0].uuid
            }
            try await refuse { $0.copies.reverse() }
            try await refuse { $0.digest[0] ^= 1 }
            try await refuse { $0.server += 1 }
            try await refuse { $0.library = "ridge" }
            try await refuse { $0.library = "la\u{212A}e" }
            try await refuse { $0.id = "other" }
            try await refuse { $0.revision += 1 }
            try sourceBytes.dropLast().write(to: library.sourceQueue, options: .atomic)
            try await refuse()
            let corrupt = try Data(contentsOf: library.sourceQueue)
            let overwrite = await player.saveSourcePlaylist(player.queueRequest, source, record: record, replacing: nil)
            let unchanged = try Data(contentsOf: library.sourceQueue)
            precondition(!overwrite && unchanged == corrupt)
            try sourceBytes.write(to: library.sourceQueue, options: .atomic)
            let wav = library.file(source.copies[0].uuid)
            var altered = silent
            altered[altered.count - 1] ^= 1
            try altered.write(to: wav, options: .atomic)
            try await refuse()
            try silent.write(to: wav, options: .atomic)

            let restored = await player.restoreSourcePlaylist(player.queueRequest, source)
            let disk = try library.restore()
            precondition(restored && disk == player.snapshot && player.snapshot.order == [1, 2, 1])
            precondition(player.snapshot.index == 2 && player.current?.track.title == "Edited locally")
            precondition(player.phase == .paused && output.starts.isEmpty &&
                         player.position == Format.time(frame: 1001, rate: 8000))
        }
        let output = TestOutput()
        let player = try await Player.open(library, output: output)
        precondition(player.snapshot.order == [1, 2, 1] && player.snapshot.index == 2)
        precondition(player.phase == .paused && output.starts.isEmpty &&
                     player.position == Format.time(frame: 1001, rate: 8000))
        let removed = await player.removeCopy(player.tracks[0])
        precondition(removed && player.snapshot.order == [1] && player.current == nil)
        let before = player.snapshot
        let missing = await player.restoreSourcePlaylist(player.queueRequest, source)
        let disk = try library.restore()
        precondition(!missing && disk == before && player.snapshot == before && output.starts.isEmpty)
        let local = await player.restoreQueue(player.queueRequest)
        let saved = try Data(contentsOf: library.queueFile(false))
        let bound = try Data(contentsOf: library.sourceQueue)
        let original = try Data(contentsOf: file)
        precondition(local && player.entries.map(\.track.id) == [source.copies[1].uuid])
        precondition(saved == localBytes && bound == sourceBytes && original == silent)
        print("Offline playlist remapping, equal-byte copy identity, paused repeat and local queue isolation passed.")
    }

    private static func verifyRemoval(_ root: URL, _ silent: Data) async throws {
        let files = FileManager.default
        let source = root.appendingPathComponent("Remove test.wav")
        try silent.write(to: source)
        func fresh() throws -> Library {
            let library = Library(folder: root.appendingPathComponent(UUID().uuidString))
            try files.createDirectory(at: library.folder, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            return library
        }
        func wait(_ player: Player) async {
            while player.writing { await Task.yield() }
            precondition(!player.saveFailed)
        }
        func exact(_ url: URL, _ data: Data) throws {
            let actual = try Data(contentsOf: url)
            precondition(actual == data)
        }
        func attempt(_ player: Player, _ track: Track, _ expected: Bool) async {
            let result = await player.removeCopy(track)
            precondition(result == expected)
        }

        // A saved queue can still depend on a copy absent from the working queue.
        let store = try fresh()
        let remaining: Snapshot
        let selector: Data, record: Data
        do {
            let player = try await Player.open(store, output: TestOutput())
            await player.add([source, source, source])
            let a = player.tracks[0], b = player.tracks[1], unrelated = player.tracks[2]
            precondition(a.title == b.title && a.id != b.id)
            precondition(player.libraryName(b) == b.title + ", library item 2")
            player.enqueue(a)
            player.enqueue(a)
            await wait(player)
            let saved = await player.saveQueue(player.queueRequest)
            precondition(saved)
            selector = try Data(contentsOf: store.queueIndex)
            record = try Data(contentsOf: store.queueFile(false))

            func switchQueue() async {
                for entry in player.entries { player.remove(entry.id) }
                player.enqueue(b, play: true)
                player.pause()
                player.seek(0.25)
                await wait(player)
                precondition(player.entries.map(\.track) == [b] && player.current?.track == b)
            }
            await switchQueue()
            let before = player.snapshot
            var dismissed = false
            RemoveCopyConfirmation(player: player, track: a) { dismissed = true }.cancel()
            let disk = try store.restore()
            precondition(dismissed && player.snapshot == before && disk == before)
            try exact(store.file(a.id), silent)
            try exact(source, silent)

            await attempt(player, unrelated, true)
            let restored = await player.restoreQueue(player.queueRequest)
            precondition(restored && player.entries.map(\.track) == [a, a])
            await switchQueue()
            await attempt(player, a, true)
            remaining = Snapshot(version: 1, tracks: [b], order: [1], index: 0, position: 0.25)
            precondition(player.snapshot == remaining && !files.fileExists(atPath: store.file(a.id).path))
            precondition(player.libraryName(b) == b.title)
            let accepted = await player.restoreQueue(player.queueRequest)
            precondition(!accepted && player.snapshot == remaining)
            precondition(player.notice == "A saved copy is missing. Choose Save Queue to replace the saved list.")
        }
        do {
            let reopened = try await Player.open(store, output: TestOutput())
            precondition(reopened.snapshot == remaining && reopened.phase == .paused)
            let accepted = await reopened.restoreQueue(reopened.queueRequest)
            precondition(!accepted && reopened.snapshot == remaining && reopened.canChangeQueue)
            precondition(reopened.notice == "A saved copy is missing. Choose Save Queue to replace the saved list.")
            try exact(store.queueIndex, selector)
            try exact(store.queueFile(false), record)
            try exact(store.file(remaining.tracks[0].id), silent)
            try exact(source, silent)
        }

        let library = try fresh()
        let fileB: URL
        let artB: URL
        let expected: Snapshot
        do {
            let output = TestOutput()
            let player = try await Player.open(library, output: output)
            await player.add([source, source, source])
            let original = player.tracks[0], b = player.tracks[1], c = player.tracks[2]
            fileB = library.file(b.id)
            artB = library.cover(b.id)
            try Data([1]).write(to: library.cover(original.id))
            try Data([2]).write(to: artB)
            precondition(player.rename(original, to: "Violet River"))
            await wait(player)
            await attempt(player, original, false)
            let a = player.tracks[0]
            for track in [a, b, a, c, b, a] { player.enqueue(track) }
            precondition(player.writing)
            await attempt(player, a, false)
            let ids = player.entries.map(\.id)
            player.select(ids[4])
            await wait(player)
            await attempt(player, a, false)
            player.pause()
            player.seek(0.25)
            await wait(player)
            let prior = player.snapshot
            let backup = library.folder.appendingPathComponent("backup")
            try files.moveItem(at: library.state, to: backup)
            try files.createDirectory(at: library.state, withIntermediateDirectories: false)
            await attempt(player, a, false)
            precondition(player.snapshot == prior && !player.removalBlocked)
            try exact(library.file(a.id), silent)
            try exact(library.cover(a.id), Data([1]))
            try files.removeItem(at: library.state)
            try files.moveItem(at: backup, to: library.state)

            // The old checkpoint remains readable while a new atomic
            // replacement cannot be created in this private test folder.
            do {
                precondition(chmod(library.folder.path, 0o500) == 0)
                defer { precondition(chmod(library.folder.path, 0o700) == 0) }
                let old = try library.restore()
                precondition(old == prior)
                await attempt(player, a, false)
                let disk = try library.restore()
                precondition(disk == prior && player.snapshot == prior && player.canRemoveCopy)
                try exact(library.file(a.id), silent)
                try exact(library.cover(a.id), Data([1]))
            }
            let oldCommand = ContinuousClock.now
            await attempt(player, a, true)
            expected = Snapshot(version: 1, tracks: [b, c], order: [1, 2, 1], index: 2, position: 0.25)
            precondition(!player.removalBlocked && player.current?.id == ids[4])
            precondition(player.phase == .paused && player.entries.map(\.id) == [ids[1], ids[3], ids[4]])
            precondition(player.catalog.filter("Violet").isEmpty && player.catalog.filter("Remove") == [b, c])
            player.apply(.play, receivedAt: oldCommand)
            player.select(ids[0])
            output.callbacks[0](.ended)
            precondition(player.snapshot == expected && !player.active && output.starts.count == 1)
            precondition(!files.fileExists(atPath: library.file(a.id).path))
            precondition(!files.fileExists(atPath: library.cover(a.id).path))
            player.enqueue(b)
            let newID = player.entries.last!.id
            precondition(newID > ids.max()!)
            player.remove(newID)
            await wait(player)
        }
        try exact(source, silent)
        try exact(fileB, silent)
        try exact(artB, Data([2]))
        do {
            let player = try await Player.open(library, output: TestOutput())
            precondition(player.snapshot == expected)
            await attempt(player, expected.tracks[0], true)
            precondition(player.current == nil && player.position == 0 && player.phase == .ready)
            precondition(player.entries.map(\.number) == [1])
            let c = player.tracks[0]
            player.remove(player.entries[0].id)
            await wait(player)
            await attempt(player, c, true)
            precondition(player.tracks.isEmpty && player.entries.isEmpty)
            await player.add([source])
            await wait(player)
            precondition(player.tracks.count == 1 && player.tracks[0].id != c.id)
        }

        // Crash after the marked checkpoint, after either leaf or just
        // before clearing the marker. Only the named private files can go.
        for cut in 0..<4 {
            let store = try fresh()
            let a = try store.copy(source, available: Library.quota)
            let b = try store.copy(source, available: Library.quota)
            let wav = store.file(a.id), art = store.cover(a.id)
            try Data([1]).write(to: art)
            let before = Snapshot(version: 1, tracks: [a, b], order: [1, 2, 1], index: 1, position: 0.25)
            let after = Snapshot(version: 1, tracks: [b], order: [1], index: 0, position: 0.25)
            do {
                let writer = try Library.Writer(store)
                try writer.save(before)
                let invalid = Snapshot(version: 1, tracks: [b], order: [1], index: 0, position: 0)
                reject { _ = try writer.stageRemoval(before: before, after: invalid, track: a) }
                let marked = try writer.stageRemoval(before: before, after: after, track: a)
                precondition(marked.version == 2 && marked.removal?.id == a.id)
                reject { try writer.save(before) }
                var corrupt = Snapshot(version: 2, tracks: [a], order: [], index: nil, position: 0)
                corrupt.removal = marked.removal
                reject { try corrupt.validate() }
            }
            if cut & 1 != 0 { try files.removeItem(at: wav) }
            if cut & 2 != 0 { try files.removeItem(at: art) }
            if cut == 3 {
                let writer = try Library.Writer(store)
                guard let marked = try store.restore() else { throw LocalError.session }
                precondition(chmod(store.folder.path, 0o500) == 0)
                defer { precondition(chmod(store.folder.path, 0o700) == 0) }
                do {
                    _ = try writer.finishRemoval(marked)
                    preconditionFailure("Cleared marker despite failed write")
                } catch let error as CocoaError {
                    precondition(error.code == .fileWriteNoPermission)
                }
                let disk = try store.restore()
                precondition(disk == marked)
                reject { try writer.save(after) }
            }
            let player = try await Player.open(store, output: TestOutput())
            let disk = try store.restore()
            precondition(!player.removalBlocked && player.snapshot == after && disk == after)
            precondition(!files.fileExists(atPath: wav.path) && !files.fileExists(atPath: art.path))
            try exact(store.file(b.id), silent)
        }

        for kind in 0..<6 {
            let store = try fresh()
            let a = try store.copy(source, available: Library.quota)
            let wav = store.file(a.id), art = store.cover(a.id)
            let kept = store.folder.appendingPathComponent("kept")
            if kind != 4 { try Data([1]).write(to: art) }
            let before = Snapshot(version: 1, tracks: [a], order: [1], index: 0, position: 0.25)
            let after = Snapshot(version: 1, tracks: [], order: [], index: nil, position: 0)
            let marked: Snapshot
            do {
                let writer = try Library.Writer(store)
                try writer.save(before)
                marked = try writer.stageRemoval(before: before, after: after, track: a)
            }
            let affected = kind == 5 ? wav : art
            if kind != 4 { try files.moveItem(at: affected, to: kept) }
            switch kind {
            case 0: try files.createSymbolicLink(at: art, withDestinationURL: source)
            case 1: try files.linkItem(at: source, to: art)
            case 2: try files.createDirectory(at: art, withIntermediateDirectories: false)
            case 5: try silent.write(to: wav, options: .withoutOverwriting)
            default: try Data([9]).write(to: art)
            }
            let player = try await Player.open(store, output: TestOutput())
            precondition(player.cleanupRequired && player.removalBlocked)
            player.checkpoint()
            await player.add([source])
            await player.retryRemoval()
            let saved = try store.restore()
            precondition(saved == marked && player.cleanupRequired && player.tracks.isEmpty && !player.writing)
            try exact(wav, silent)
            try exact(source, silent)
            if kind >= 3 && kind != 5 { try exact(art, Data([9])) }
            try files.removeItem(at: affected)
            if kind != 4 { try files.moveItem(at: kept, to: affected) }
            await player.retryRemoval()
            let disk = try store.restore()
            precondition(disk == after && !player.removalBlocked && !files.fileExists(atPath: wav.path))
        }
        try exact(source, silent)
        print("Saved copy removal preserves the selected duplicate and recovers four interruptions and six changed leaves.")
    }

    private static func verifyAudioChanges(_ root: URL, _ saved: Snapshot) async throws {
        let folder = root.appendingPathComponent("interruptions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let library = Library(folder: folder)
        try Library.Writer(library).save(saved)
        let output = TestOutput()
        let player = try await Player.open(library, output: output)
        let occurrence = player.current
        let changes: [Player.AudioChange] = [.interruptionBegan, .unplugged, .noOutput,
                                             .servicesLost, .servicesReset]
        for change in changes {
            for playing in [false, true] {
                let discarded = change == .servicesLost || change == .servicesReset
                let before = output.stops.count
                player.toggle()
                let started = output.starts.count
                let stale = output.callbacks[before]
                precondition(player.phase == .preparing && output.starts.last == player.position)
                output.canSample = playing && !discarded
                if playing {
                    stale(.started("Synthetic route"))
                    output.cursor = player.position + 0.01
                    precondition(player.phase == .playing)
                }
                let expectedPosition = output.canSample ? output.cursor : player.position
                let pendingCommand = ContinuousClock.now
                player.receive(change)
                let paused = player.snapshot
                precondition(player.phase == .paused && player.status != "Paused" && player.route == nil)
                precondition(player.current == occurrence && player.position == expectedPosition)
                player.receive(change)
                player.receive(.interruptionEnded)
                player.apply(.play, receivedAt: pendingCommand)
                player.apply(.next, receivedAt: pendingCommand)
                player.apply(.seek(0), receivedAt: pendingCommand)
                stale(.started("Stale route"))
                stale(.ended)
                stale(.failed)
                precondition(player.phase == .paused && player.notice == nil && player.route == nil)
                precondition(player.snapshot == paused && output.starts.count == started)
                precondition(output.stops.count == before + 1 && output.stops.last == discarded)
                player.apply(.play, receivedAt: .now)
                let fresh = output.callbacks[before + 1]
                fresh(.started("Replacement"))
                // Neither an old stop nor an interruption-end event may affect
                // the new explicit request, even for the same occurrence.
                stale(.failed)
                stale(.ended)
                player.receive(.interruptionEnded)
                precondition(player.phase == .playing && player.route == "Replacement")
                output.canSample = true
                output.cursor = player.position
                player.pause()
                precondition(player.status == "Paused" && player.current == occurrence)
            }
        }
        while player.writing { await Task.yield() }
        let restored = try library.restore()
        precondition(restored == player.snapshot && restored?.index == saved.index)
        print("10 interruption and route cases passed in preparation and playback, including stale callbacks.")
    }

    private static func verifyTeardown(_ root: URL, _ saved: Snapshot) async throws {
        let folder = root.appendingPathComponent("teardown")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let library = Library(folder: folder)
        try Library.Writer(library).save(saved)
        let output = TestOutput()
        let player = try await Player.open(library, output: output)
        let first = player.entries[0], second = player.entries[1]
        precondition(first.track == second.track && first.id != second.id)
        var failures = 0
        for action in ["next", "select", "seek", "failure"] {
            player.select(first.id)
            let callback = output.callbacks.last!
            let starts = output.starts.count
            callback(.started("Temporary output"))
            while player.writing { await Task.yield() }
            output.canSample = true
            output.cursor = 0.25
            player.sample()
            if action == "failure" {
                output.canSample = false
                callback(.failed)
                player.receive(.servicesLost)
            } else {
                output.onStop = { [weak player] in player?.receive(.unplugged) }
                switch action {
                case "next": player.next()
                case "select": player.select(second.id)
                default: player.seek(0.3)
                }
                output.onStop = nil
            }
            callback(.ended)
            while player.writing { await Task.yield() }
            let disk = try library.restore()
            let phase: Player.Phase = action == "failure" ? .unavailable : .paused
            if player.phase != phase || player.route != nil || player.current != first
                || output.starts.count != starts || player.position != 0.25
                || disk != player.snapshot || disk?.index != 0 || disk?.position != 0.25 {
                print("Unexpected state after \(action) during teardown")
                failures += 1
            }
            output.canSample = true
            player.pause()
        }
        guard failures == 0 else { throw LocalError.output }
        print("Retained occurrence and cursor across inline Next, selection, seek and failure orderings.")
    }

    private static func verifyExclusiveAccess(_ root: URL) async throws {
        let folder = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("Still Water.wav")
        var first: Player? = try await Player.open(Library(folder: folder))
        for importNumber in 0...2 {
            do {
                _ = try await Player.open(Library(folder: folder))
                preconditionFailure("Second writer accepted")
            } catch LocalError.busy {}
            if importNumber < 2 {
                await first!.add([source])
                while first!.writing { await Task.yield() }
                precondition(!first!.saveFailed)
            }
        }
        let expected = first!.snapshot
        precondition(expected.tracks.count == 2)
        first = nil
        let reopened = try await Player.open(Library(folder: folder))
        precondition(reopened.snapshot == expected)
        print("Single writer held across atomic saves. Independent reopen restored both copies.")
    }

    /// The system may refuse a change or keep a name from another version. The
    /// drawing has to be whole, or Settings would show an empty tile.
    @MainActor private static func iconChecks() async {
        precondition(AppIcon.allCases.map(\.rawValue) ==
            ["Cobalt", "Night", "Silver", "Graphite", "Amethyst", "Ultraviolet"])
        precondition(AppIcon.cobalt.file == nil && AppIcon.night.file == "Night")
        for file in [nil, "", "night", "MPX", "Removed"] { precondition(AppIcon(file: file) == .cobalt) }
        for icon in AppIcon.allCases { precondition(AppIcon(file: icon.file) == icon) }
        let pictures = AppIcon.allCases.compactMap { $0.picture?.dataProvider?.data as Data? }
        precondition(pictures.count == 6 && Set(pictures).count == 6 && pictures.allSatisfy { $0.count == 36 * 36 * 3 })
        let corners = pictures.map { [$0.first!, $0.last!] }
        precondition(corners[0] == [0xd5, 0xcb] && corners[1] == [0x0d, 0x17], "Sky of Cobalt and Night")
        let dock = NSBitmapImageRep(data: AppIcon.cobalt.dock!.tiffRepresentation!)!
        let middle = dock.pixelsWide / 2
        precondition(dock.colorAt(x: 1, y: 1)!.alphaComponent == 0 && dock.colorAt(x: middle, y: middle)!.alphaComponent == 1)
        var file: String? = "Silver", refuse = false, asked = 0
        let icons = IconSystem(current: { asked += 1; return file },
                               change: { if refuse { throw LocalError.busy }; file = $0 })
        for icon in [AppIcon.graphite, .cobalt, .night] {
            let accepted = await icons.choose(icon)
            precondition(accepted && icons.used == icon && file == icon.file)
            // The library draws its header and the open sheet again and again while music plays.
            let host = NSHostingView(rootView: VStack { Brand(icons: icons); AppSettings(icons: icons) }
                .frame(width: 390, height: 700))
            host.layoutSubtreeIfNeeded()
        }
        precondition(asked == 1, "Only the start asks the system. Drawing and accepted changes must not")
        (refuse, file) = (true, "Graphite")
        let refused = await icons.choose(.silver)
        precondition(!refused && icons.used == .graphite && asked == 2, "A refusal shows what the system has")
        print("Six icons: names, unknown names, drawings, choice and refusal passed.")
    }

    private static func capture<V: View>(_ view: V, _ name: String, _ width: CGFloat = 430,
                                          _ height: CGFloat = 860) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)
            else { throw LocalError.output }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:])
            else { throw LocalError.output }
        try png.write(to: URL(fileURLWithPath: "target/apple/\(name).png"))
    }
}
