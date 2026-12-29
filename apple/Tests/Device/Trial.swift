// Optional device test entry point. Stage in place of App.swift only.
#if os(iOS)
import SwiftUI
import UIKit
import AVFoundation
import os

nonisolated private func elapsed(_ start: ContinuousClock.Instant) -> Double {
    let v = start.duration(to: .now).components
    return Double(v.seconds) * 1000 + Double(v.attoseconds) / 1e15
}

nonisolated private func decimal(_ ms: Double) -> String { String(format: "%.3f", ms) }

private actor Report {
    private var content = "MPX C1 synthetic bench v1\n"
    func record(_ line: String) throws {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            else { throw LocalError.file }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        content += line + "\n"
        try Data(content.utf8).write(to: base.appendingPathComponent("mpx-c1-trial.txt"), options: .atomic)
    }
}

nonisolated private func silentWave(bits: UInt16, title: String, artist: String, album: String) -> Data {
    // Uncompressed stereo, exact 2 seconds. All sample bytes are zero.
    let width = bits / 4
    let size = UInt32(width) * 88_200
    var wave = Data("RIFF".utf8)
    func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
    }
    func length(at i: Int) {
        withUnsafeBytes(of: UInt32(wave.count - i - 4).littleEndian) {
            wave.replaceSubrange(i..<(i + 4), with: $0)
        }
    }
    put(UInt32(0))
    wave.append(contentsOf: "WAVEfmt ".utf8)
    put(UInt32(16))
    put(UInt16(1))
    put(UInt16(2))
    put(UInt32(44_100))
    put(UInt32(width) * 44_100)
    put(width)
    put(bits)
    wave.append(contentsOf: "LIST".utf8)
    let listSize = wave.count
    put(UInt32(0))
    wave.append(contentsOf: "INFO".utf8)
    for (name, value) in [("INAM", title), ("IART", artist), ("IPRD", album)] {
        wave.append(contentsOf: name.utf8)
        put(UInt32(value.utf8.count + 1))
        wave.append(contentsOf: value.utf8)
        wave.append(0)
        if wave.count % 2 != 0 { wave.append(0) }
    }
    length(at: listSize)
    wave.append(contentsOf: "data".utf8)
    put(size)
    wave.append(Data(count: Int(size)))
    length(at: 4)
    return wave
}

private struct Fixture: Sendable {
    let source: URL
    let title: String
    let artist: String
    let album: String
    let bits: UInt16

    var wave: Data { silentWave(bits: bits, title: title, artist: artist, album: album) }
    func matches(_ item: Track) -> Bool {
        item.title == title && item.artist == artist && item.album == album
            && item.format.bits == bits && item.format.frames == 88_200
            && item.format.rate == 44_100 && item.format.channels == 2
    }
}

private enum BenchError: String, Error {
    case timedOut, phase, imports, metadata, bytes, route, order, saved, search
}

nonisolated private func setup() throws -> (Library, [Fixture]) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let names = ["Still Water", "Quiet Roads", "Last Light", "Cloud Study", "Night Window", "Summer Rain"]
    let files = try names.enumerated().map { i, title in
        // Deliberately different from INAM so filename fallback cannot satisfy the title check.
        let source = base.appendingPathComponent("Recording \(i).wav")
        let file = Fixture(source: source, title: title, artist: i < 3 ? "Paper Glass" : "Ridge",
                           album: i < 3 ? "Inlet" : "Passing Through", bits: i % 2 == 0 ? 24 : 16)
        try file.wave.write(to: source, options: .withoutOverwriting)
        return file
    }
    return (Library(folder: base), files)
}

private func verifyCopies(_ files: [Fixture], _ library: Library, _ tracks: [Track]) async throws {
    try await Task.detached(priority: .utility) {
        guard files.count == 6, tracks.count == files.count else { throw BenchError.imports }
        for (file, item) in zip(files, tracks) {
            guard file.matches(item) else { throw BenchError.metadata }
            let expected = file.wave
            let copy = library.file(item.id)
            guard copy != file.source, item.bytes == expected.count,
                  try Data(contentsOf: file.source) == expected,
                  try Data(contentsOf: copy) == expected else { throw BenchError.bytes }
        }
    }.value
}

@MainActor
private func checkRoute(_ player: Player, report: Report) async throws {
    let session = AVAudioSession.sharedInstance()
    let rate = session.sampleRate
    let channels = session.outputNumberOfChannels
    guard player.phase == .playing, session.category == .playback,
          rate.isFinite, (1...1_000_000).contains(rate), channels > 0,
          player.route == "Float32 mix → \(Int(rate)) Hz · \(channels) ch" else {
        throw BenchError.route
    }
    try await report.record("mix=float32 session_hz=\(decimal(rate)) session_channels=\(channels) announced=matched")
}

@MainActor
private func waitUntil(_ player: Player, limit: Double = 6000, _ ready: () -> Bool) async throws {
    let start = ContinuousClock.now
    try Task.checkCancellation()
    while !ready() {
        guard player.phase != .unavailable else { throw BenchError.phase }
        guard elapsed(start) < limit else { throw BenchError.timedOut }
        try await Task.sleep(for: .milliseconds(15))
    }
}

@MainActor
private func saved(_ player: Player) async throws -> Snapshot {
    try await waitUntil(player) { !player.writing }
    let state = player.snapshot
    guard !player.saveFailed,
          try await Task.detached(priority: .utility, operation: { [library = player.library] in
              try library.restore()
          }).value == state else { throw BenchError.saved }
    return state
}

@MainActor
private func prepare(_ library: Library, files: [Fixture], report: Report) async throws -> Snapshot {
    let meter = MeasuredOutput(Output())
    let player = try await Player.open(library, output: meter)
    defer { player.pause() }
    let start = ContinuousClock.now
    await player.add(files.map(\.source))
    let importTime = elapsed(start)
    let items = player.tracks
    try await verifyCopies(files, library, items)
    guard player.catalog.filter("Paper Glass") == Array(items.prefix(3)),
          player.catalog.filter("Passing Through") == Array(items.suffix(3)),
          player.catalog.filter("Cloud Study") == [items[3]] else { throw BenchError.search }
    try await report.record("imports=6 pcm16=3 pcm24=3 frames_each=88200 hz=44100 stereo=1 " +
                            "ms=\(decimal(importTime)) titles=6 artists=6 albums=6 bytes=exact tags_search=ok")
    player.enqueue(items[0])
    player.enqueue(items[1])
    player.enqueue(items[0])
    guard player.entries.count == 3 else { throw BenchError.order }
    let first = player.entries[0], lead = player.entries[1], duplicate = player.entries[2]
    player.move(lead.id, to: 0)
    guard player.entries == [lead, first, duplicate], first.id != duplicate.id,
          first.track == duplicate.track else { throw BenchError.order }
    try await report.record("reorder=ok order=2,1,1 distinct_occurrences=ok")
    let begin = ContinuousClock.now
    try Task.checkCancellation()
    player.select(lead.id)
    try await waitUntil(player) { player.phase == .playing && player.current == lead }
    try await report.record("pcm16_playing_ms=\(decimal(elapsed(begin)))")
    try await checkRoute(player, report: report)
    try await waitUntil(player) {
        player.sample()
        return player.phase == .playing && player.current == lead && player.position > 1.5
    }
    try await waitUntil(player) { player.phase == .playing && player.current == first }
    try await checkRoute(player, report: report)
    let leadEvents: [MeasuredOutput.Event] = [.requested(16, 0), .started, .ended, .requested(24, 0), .started]
    guard meter.matches(leadEvents) else { throw BenchError.phase }
    try await report.record("pcm16_advanced=ok pcm24_first_playing=ok")
    try await waitUntil(player) {
        player.sample()
        return player.phase == .playing && player.current == first && player.position > 0.2
    }
    player.pause()
    let before = player.position
    player.seek(0.5)
    guard player.phase == .paused, player.route == nil, player.position == 0.5, player.current == first else {
        throw BenchError.phase
    }
    let snapshot = try await saved(player)
    guard meter.matches(leadEvents), snapshot.index == 1, snapshot.order == [2, 1, 1] else { throw BenchError.saved }
    try await report.record("pause_ms=\(decimal(before * 1000)) seek_ms=500 saved_index=1")
    return snapshot
}

@MainActor
private func reopen(_ library: Library, meter: MeasuredOutput) async throws -> Player {
    // The prior save task may be releasing the exclusive writer.
    for _ in 0..<20 {
        do { return try await Player.open(library, output: meter) }
        catch LocalError.busy { try await Task.sleep(for: .milliseconds(50)) }
    }
    throw LocalError.busy
}

@MainActor
private func finishPlayback(_ player: Player, meter: MeasuredOutput, expected: Snapshot,
                            report: Report) async throws {
    guard player.phase == .paused, player.route == nil,
          player.snapshot == expected, player.entries.count == 3 else {
        throw BenchError.saved
    }
    let first = player.entries[1], second = player.entries[2]
    guard player.current == first, first.id != second.id, first.track == second.track else {
        throw BenchError.order
    }
    try await report.record("reopen=paused index=1 position_ms=500")
    let start = ContinuousClock.now
    try Task.checkCancellation()
    player.toggle()
    try await waitUntil(player) {
        player.sample()
        return player.phase == .playing && player.current == first && player.position > 1.5
    }
    try await waitUntil(player) { player.phase == .playing && player.current == second }
    let advanced = elapsed(start)
    try await checkRoute(player, report: report)
    let firstEvents: [MeasuredOutput.Event] = [.requested(24, 0.5), .started, .ended, .requested(24, 0), .started]
    guard meter.matches(firstEvents) else { throw BenchError.phase }
    try await report.record("first_duplicate_completed=ok second_duplicate_playing=ok advance_ms=\(decimal(advanced))")
    try await waitUntil(player) {
        player.sample()
        return player.phase == .playing && player.current == second && player.position > 1.5
    }
    try await waitUntil(player) { player.phase == .ended && player.current == nil }
    let completed = firstEvents + [.ended]
    guard player.route == nil, !player.active, meter.matches(completed) else { throw BenchError.phase }
    try await report.record("second_duplicate_completed=ok queue_ended=ok resumed_pair_ms=\(decimal(elapsed(start)))")
    _ = try await saved(player)
    // Cancel immediately before any queued decoder task can deliver output.
    player.select(second.id)
    player.pause()
    player.seek(0.5)
    let final = try await saved(player)
    try await Task.sleep(for: .milliseconds(120))
    guard final.index == 2, player.phase == .paused, player.current == second, final.position == 0.5,
          player.route == nil, player.snapshot == final, meter.matches(completed + [.requested(24, 0)])
        else { throw BenchError.saved }
    try await report.record("final_selection=second_duplicate paused_ms=500")
}

#if targetEnvironment(simulator)
nonisolated private func freeHostBytes() -> Int {
    var vm = vm_statistics64()
    var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let capacity = Int(n)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &vm) { values in
        values.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(host, HOST_VM_INFO64, $0, &n)
        }
    }
    guard result == KERN_SUCCESS, Int(n) == capacity, vm.free_count > vm.speculative_count else { return 0 }
    return Int(vm.free_count - vm.speculative_count) * Int(getpagesize())
}
#endif

// Use one observation for the decision and its failure report.
nonisolated private func resourceHold(_ count: Int) -> String? {
    guard !Task.isCancelled else { return "cancelled" }
    let thermal = ProcessInfo.processInfo.thermalState
    guard thermal == .nominal || thermal == .fair else { return "thermal" }
    let remaining = os_proc_available_memory()
    #if targetEnvironment(simulator)
    // A simulator can report zero for the app limit. Always require free host memory.
    let free = freeHostBytes()
    guard trialFits(count, process: remaining, simulatorFree: free) else {
        return "memory process_bytes=\(remaining) host_free_bytes=\(free)"
    }
    #else
    guard trialFits(count, process: remaining) else { return "memory" }
    #endif
    return nil
}

nonisolated private func benchmark(_ count: Int, format: Format, report: Report) async throws -> Bool {
    let prefix = "rows=\(count)"
    if let hold = resourceHold(count) {
        try await report.record("\(prefix) skipped=memory_or_thermal reason=\(hold)")
        return false
    }
    try await report.record("\(prefix) preparing")
    var rows: [Track] = []
    rows.reserveCapacity(count)
    for i in 0..<count {
        if i % 16384 == 0, let hold = resourceHold(0) {
            try await report.record("\(prefix) stopped=memory_or_thermal reason=\(hold)")
            return false
        }
        rows.append(Track(id: UUID(), title: "Song \(i)", artist: "Artist \(i % 173)",
                          album: i == count - 1 ? "Last needle" : "Release \(i)",
                          format: format, bytes: Int64(format.frames) * 4 + 44))
    }
    let build = ContinuousClock.now
    let catalog = TrackCatalog(rows)
    let preparation = elapsed(build)
    try await report.record("\(prefix) index_ms=\(decimal(preparation)) index_bytes=\(catalog.indexBytes)")
    let artist = stride(from: 172, to: count, by: 173).map { rows[$0] }
    let last = Array(rows.suffix(1))
    for (field, query, oracle) in [("album", "needle", last), ("title", "Song \(count - 1)", last),
                                    ("artist", "Artist 172", artist)] {
        let window = ContinuousClock.now
        var values: [Double] = []
        var mismatches = 0
        for _ in 0...20 {
            guard resourceHold(0) == nil, elapsed(window) < 10_000 else {
                try await report.record("\(prefix) field=\(field) incomplete=\(values.count) " +
                                        "reason=budget_or_pressure mismatches=\(mismatches)")
                guard mismatches == 0 else { throw BenchError.search }
                return false
            }
            let start = ContinuousClock.now
            let result = catalog.filter(query)
            values.append(elapsed(start))
            if result != oracle { mismatches += 1 }
        }
        let first = values.removeFirst()
        values.sort()
        try await report.record("\(prefix) field=\(field) expected_hits=\(oracle.count) mismatches=\(mismatches) " +
                                "first_ms=\(decimal(first)) warm_n=20 p50_ms=\(decimal(values[9])) " +
                                "p95_ms=\(decimal(values[18])) worst_ms=\(decimal(values[19]))")
        guard mismatches == 0 else { throw BenchError.search }
    }
    return true
}

// Capture a dedicated, read-only SwiftUI subtree. No window enumeration,
// screen capture, input handlers or user-provided media in this test.
@MainActor
private final class Capture {
    weak var host: UIViewController?
    private(set) var preview: UIImage?

    func save(_ live: Player, imported: Snapshot) async -> Bool {
        guard live.phase == .paused, live.snapshot.index == 2, live.tracks == imported.tracks,
              live.snapshot.order == imported.order, !live.importing, !live.saveFailed,
              live.notice == nil, live.position == 0.5, live.route == nil,
              let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let host, host.presentedViewController == nil, let view = host.viewIfLoaded,
              !view.isUserInteractionEnabled, !view.isHidden, !view.bounds.isEmpty,
              let window = view.window, window.isKeyWindow, window.windowLevel == .normal,
              window.rootViewController?.presentedViewController == nil,
              window.windowScene?.activationState == .foregroundActive else { return false }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = min(3, view.traitCollection.displayScale)
        guard view.bounds.width * view.bounds.height * format.scale * format.scale < 12_000_000
            else { return false }
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds, format: format)
        var drawn = false
        let image = renderer.image { _ in
            drawn = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        guard drawn, let data = image.pngData() else { return false }
        preview = image
        return await Task.detached(priority: .utility) {
            do {
                try data.write(to: base.appendingPathComponent("mpx-c1-shelf.png"), options: .atomic)
                return true
            } catch { return false }
        }.value
    }
}

private struct SyntheticShelf: UIViewControllerRepresentable {
    let player: Player
    let capture: Capture

    func makeUIViewController(context: Context) -> UIViewController {
        let content = Shelf(player: player).disabled(true).allowsHitTesting(false).accessibilityHidden(true)
        let host = UIHostingController(rootView: content)
        host.view.isUserInteractionEnabled = false
        capture.host = host
        return host
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        controller.view.isUserInteractionEnabled = false
    }
}

@main @MainActor
struct MPX: App {
    @Environment(\.scenePhase) private var scene
    @ViewState private var player: Player?
    @ViewState private var job: Task<Void, Never>?
    @ViewState private var capture = Capture()
    @ViewState private var status = "Preparing synthetic recordings"

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                Text(status).font(.callout).multilineTextAlignment(.center).padding()
                if let player {
                    SyntheticShelf(player: player, capture: capture)
                } else if let image = capture.preview {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel("Paused shelf with six synthetic recordings")
                } else {
                    Spacer()
                    Text("MPX").font(.largeTitle.bold())
                    Spacer()
                }
            }
            .preferredColorScheme(.dark)
            .onChange(of: scene, initial: true) { _, phase in
                if phase == .active, job == nil {
                    job = Task { await run() }
                } else if phase != .active {
                    player?.pause()
                    job?.cancel()
                }
            }
        }
    }

    // Release the live view and controls after the single capture. Only its
    // synthetic still image remains visible during the independent scale test.
    private func resume(_ library: Library, files: [Fixture], expected: Snapshot,
                        report: Report) async throws -> (Format, Bool) {
        let meter = MeasuredOutput(Output())
        let live = try await reopen(library, meter: meter)
        defer {
            player = nil
            live.pause()
        }
        try await finishPlayback(live, meter: meter, expected: expected, report: report)
        try await verifyCopies(files, library, live.tracks)
        try await report.record("after_playback=exact")
        player = live
        try await Task.sleep(for: .milliseconds(600))
        let captured = await capture.save(live, imported: expected)
        try await report.record(captured ? "shelf_png=written" : "shelf_png=skipped")
        guard let format = live.tracks.first(where: { $0.format.bits == 16 })?.format,
              live.phase == .paused, live.snapshot.index == 2, live.position == 0.5,
              live.route == nil, !live.saveFailed else { throw BenchError.phase }
        return (format, captured)
    }

    private func run() async {
        let report = Report()
        var stage = "setup"
        do {
            #if targetEnvironment(simulator)
            try await report.record("started target=simulator")
            #else
            try await report.record("started target=device")
            #endif
            let (library, files) = try await Task.detached(priority: .utility) { try setup() }.value
            try Task.checkCancellation()
            stage = "import_pause_seek"
            status = "Checking playback with silent recordings"
            let expected = try await prepare(library, files: files, report: report)
            stage = "reopen_resume_capture"
            status = "Checking repeated recordings"
            let (format, captured) = try await resume(library, files: files, expected: expected, report: report)
            stage = "manual_next"
            for row in try await MeasuredOutput.manualNext([files[1].source, files[0].source]) {
                try await report.record(row)
            }
            stage = "search"
            var complete = captured
            for count in [1_000, 100_000, 1_000_000] {
                status = "Measuring search across \(count.formatted()) albums"
                let task = Task.detached(priority: .utility) {
                    try await benchmark(count, format: format, report: report)
                }
                let measured = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                     onCancel: { task.cancel() })
                try Task.checkCancellation()
                if !measured {
                    complete = false
                    break
                }
            }
            try Task.checkCancellation()
            try await report.record(complete ? "status=pass" : "status=inconclusive")
            status = complete ? "Synthetic checks passed" : "Some measurements are incomplete"
        } catch {
            player?.pause()
            let reason = (error as? BenchError)?.rawValue ?? "local_operation"
            let result = Task.isCancelled ? "status=inconclusive reason=scene_changed" :
                "status=failed stage=\(stage) reason=\(reason)"
            try? await report.record(result)
            status = "The synthetic test stopped during \(stage)."
        }
    }
}
#endif
