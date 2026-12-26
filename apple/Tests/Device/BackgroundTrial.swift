// Optional device test entry point. Stage in place of App.swift only.
#if os(iOS)
import SwiftUI
import AVFoundation
import Observation
import UIKit

private typealias Tick = ContinuousClock.Instant
private func seconds(_ start: Tick, _ end: Tick = .now) -> Double {
    let elapsed = start.duration(to: end).components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
}
private func dec(_ value: Double) -> String { String(format: "%.3f", value) }

// One small, fixed-size synthetic source. Only the app's temporary directory is used.
nonisolated private func generate() throws -> (Library, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,
                                                                                isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let url = folder.appendingPathComponent("MPX Background Trial.wav")
    let length = 65 * 44_100 * 2
    var header = Data("RIFF".utf8)
    func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
    }
    put(UInt32(length + 36))
    header.append(contentsOf: "WAVEfmt ".utf8)
    put(UInt32(16))
    put(UInt16(1))
    put(UInt16(1))
    put(UInt32(44_100))
    put(UInt32(88_200))
    put(UInt16(2))
    put(UInt16(16))
    header.append(contentsOf: "data".utf8)
    put(UInt32(length))
    try header.write(to: url, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    try file.seekToEnd()
    let block = Data(count: 65_536)
    var remaining = length
    while remaining > 0 {
        try Task.checkCancellation()
        let n = min(block.count, remaining)
        try file.write(contentsOf: block.prefix(n))
        remaining -= n
    }
    try file.synchronize()
    return (Library(folder: folder), url)
}

// No simulated events. This forwards the actual native output and counts
// completion callbacks separately from observed changes in the queue.
@MainActor
private final class Meter: PlaybackOutput {
    private let native = Output()
    private(set) var requests = 0
    private(set) var starts = 0
    private(set) var ends = 0
    private(set) var failures = 0
    private(set) var unexpected = false
    var position: Double? { native.position }
    func stop(discardGraph: Bool) { native.stop(discardGraph: discardGraph) }

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        if requests != ends || seconds != 0 { unexpected = true }
        requests += 1
        native.play(path: path, format: format, seconds: seconds) { [weak self] event in
            if let self {
                switch event {
                case .started:
                    starts += 1
                    if starts != requests { unexpected = true }
                case .ended:
                    ends += 1
                    if ends != starts { unexpected = true }
                case .failed: failures += 1
                }
            }
            notify(event)
        }
    }
}

@MainActor @Observable
private final class Trial {
    private enum Phase { case idle, preparing, waiting, observing, finished }
    private var phase = Phase.idle
    private var scene = ScenePhase.inactive
    private var player: Player?
    private let meter = Meter()
    private var path: URL?
    #if targetEnvironment(simulator)
    private var report = "MPX C1 iOS background trial v1 target=simulator\n"
    #else
    private var report = "MPX C1 iOS background trial v1 target=device\n"
    #endif
    private var launch = Tick.now
    private var ready: Tick?
    private var background: Tick?
    private var previousPoll: Tick?
    private var previousProgress: Tick?
    private var previousIndex = 0
    private var previousCursor = 0.0
    private var backgroundCursor = 0.0
    private var progressAtCheckpoint = 0.0
    private var nextCheckpoint = 30.0
    private var maxGap = 0.0
    private var maxFlat = 0.0
    private var polls = 0
    private var regressions = 0
    private var transitions = 0
    private var initialEnds = 0
    private var samplesWithProgress = 0
    private var lastObserved = 0.0
    private(set) var heading = "Preparing silent audio"
    private(set) var message = "Keep MPX open until playback starts."
    private(set) var remaining = 120
    var done: Bool { phase == .finished }
    var waiting: Bool { phase == .waiting }

    // The report contains no identifiers. Preserve a last complete checkpoint
    // in case the OS suspends the process or the next write fails while locked.
    @discardableResult private func log(_ text: String) -> Bool {
        guard let path, report.utf8.count < 64 * 1024 else { return false }
        report += "t_s=\(dec(seconds(launch))) \(text)\n"
        do {
            try Data(report.utf8).write(to: path, options: .atomic)
            return true
        } catch { return false }
    }

    private func metrics() -> String {
        let delta = background == nil ? 0 : previousCursor - backgroundCursor
        let position = previousCursor - Double(previousIndex) * 65
        return "observed_bg_s=\(dec(lastObserved)) cursor_delta_s=\(dec(delta)) " +
            "occurrence=\(previousIndex + 1) position_s=\(dec(position)) " +
            "polls=\(polls) advancing_polls=\(samplesWithProgress) " +
            "max_gap_s=\(dec(maxGap)) max_flat_s=\(dec(maxFlat)) " +
            "regressions=\(regressions) transitions=\(transitions) " +
            "starts=\(meter.starts) ends=\(meter.ends) failures=\(meter.failures)"
    }

    private func stop(_ reason: String, passed: Bool = false) {
        guard !done else { return }
        phase = .finished
        let result = passed ? "pass" : "inconclusive"
        let recorded = log("status=\(result) reason=\(reason) \(metrics())")
        player?.pause()
        player = nil
        heading = passed && recorded ? "30 minutes observed" : "Test incomplete"
        message = recorded
            ? (passed ? "Background playback progress was observed. The player is paused."
                      : "Playback stopped. \(reason.replacingOccurrences(of: "_", with: " ")).")
            : "The report could not be saved. Playback stopped."
    }

    func cancel() { stop("manual_stop") }

    func sceneChanged(_ value: ScenePhase) {
        scene = value
        guard phase != .idle, !done else { return }
        // A return to inactive or foreground ends the trial. Never add disjoint intervals.
        if phase == .observing && value != .background {
            stop("left_background")
            return
        }
        if value == .background {
            guard phase == .waiting, let ready, seconds(ready) < 120, let player,
                  player.phase == .playing else {
                stop("background_before_ready_or_after_deadline")
                return
            }
            // Begin at the first cursor observation made in the background.
            sample(player)
        }
    }

    private func checkResources() -> Bool {
        let heat = ProcessInfo.processInfo.thermalState
        guard heat == .nominal || heat == .fair else {
            stop("thermal_pressure")
            return false
        }
        return true
    }

    func memoryWarning() {
        if phase != .idle { stop("memory_pressure") }
    }

    // Poll the actual node cursor. A new occurrence is legitimate only when
    // the previous one finished in the native adapter and the queue advanced
    // by exactly one. Never join observations across a long scheduling gap.
    private func sample(_ live: Player) {
        guard !done, checkResources() else { return }
        let now = Tick.now
        guard seconds(launch, now) < 1960 else { stop("overall_timeout"); return }
        guard live.phase == .playing || live.phase == .preparing else {
            switch live.phase {
            case .paused: stop("paused_or_interrupted")
            case .ended: stop("early_end")
            default: stop("output_failure")
            }
            return
        }
        guard !live.saveFailed else { stop("checkpoint_failed"); return }
        guard !meter.unexpected, meter.failures == 0 else { stop("unexpected_transport"); return }
        guard let current = live.current, let index = live.entries.firstIndex(of: current),
              live.entries.count == 32, current.number == 1 else { stop("invalid_queue"); return }
        live.sample()
        let pos = live.position
        guard pos.isFinite, (0...65).contains(pos) else { stop("invalid_cursor"); return }
        let cursor = Double(index) * 65 + pos
        let gap = previousPoll.map { seconds($0, now) } ?? 0
        let flat = previousProgress.map { seconds($0, now) } ?? 0
        let change = cursor - previousCursor
        if phase == .observing {
            guard scene == .background else { stop("left_background"); return }
            maxGap = max(maxGap, gap)
            maxFlat = max(maxFlat, flat)
            polls += 1
            guard gap <= 3 else { stop("poll_gap_over_3s"); return }
            guard flat <= 3 else { stop("cursor_stall_over_3s"); return }
        }
        if change < -0.001 {
            regressions += 1
            stop("cursor_regression")
            return
        }
        if previousPoll != nil && change > gap + 0.75 { stop("cursor_jump"); return }
        let advanced = index != previousIndex
        guard index == meter.ends && meter.requests == index + 1 &&
                (live.phase != .playing || meter.starts == index + 1) else {
            stop("missing_native_transition"); return
        }
        if advanced {
            guard index == previousIndex + 1, previousCursor >= Double(index) * 65 - 3.1,
                  pos <= 3.1 else { stop("unexpected_transition"); return }
            if phase == .observing { transitions += 1 }
        }
        previousPoll = now
        if change > 0.001 {
            previousProgress = now
            if phase == .observing { samplesWithProgress += 1 }
        }
        previousCursor = cursor
        previousIndex = index
        if phase == .waiting {
            guard let ready, seconds(ready, now) < 120 else { stop("no_background_within_120s"); return }
            remaining = max(0, 120 - Int(seconds(ready, now)))
            if scene == .background {
                guard live.phase == .playing, meter.position != nil else {
                    stop("missing_initial_render_time"); return
                }
                phase = .observing
                background = now
                previousProgress = now
                backgroundCursor = cursor
                initialEnds = meter.ends
                heading = "Observing playback"
                message = "Leave MPX in the background for 30 minutes."
                guard log("status=partial event=background \(metrics())") else { stop("log_failed"); return }
            }
        }
        if let background {
            lastObserved = seconds(background, now)
        }
        if advanced {
            guard log("status=partial event=transition from=\(index) to=\(index + 1) \(metrics())") else {
                stop("log_failed"); return
            }
        }
        guard phase == .observing else { return }
        let progress = cursor - backgroundCursor
        if lastObserved >= nextCheckpoint {
            guard progress - progressAtCheckpoint >= 26 else { stop("insufficient_interval_progress"); return }
            progressAtCheckpoint = progress
            nextCheckpoint += 30
            guard log("status=partial event=checkpoint \(metrics())") else { stop("log_failed"); return }
        }
        // A qualifying run must show sustained cursor progress.
        // Polling cannot prove sample continuity.
        if lastObserved >= 1800, live.phase == .playing, meter.position != nil, change > 0.001 {
            guard samplesWithProgress >= 600, transitions >= 27, transitions == meter.ends - initialEnds,
                  progress >= 0.98 * lastObserved, progress <= lastObserved + 1 else {
                stop("insufficient_cursor_evidence"); return
            }
            stop("background_cursor_progress", passed: true)
        }
    }

    func run(scene phaseAtLaunch: ScenePhase) async {
        guard phase == .idle else { return }
        launch = .now
        phase = .preparing
        scene = phaseAtLaunch
        do {
            guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                else { stop("cache_unavailable"); return }
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            path = base.appendingPathComponent("mpx-c1-background.txt")
            guard log("status=partial event=setup pcm16=1 mono=1 rate=44100 seconds=65 repeats=32 target_s=1800")
                else { stop("log_failed"); return }
            while scene != .active && !done {
                guard seconds(launch) < 10 else { stop("foreground_timeout"); return }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !done, checkResources() else { return }
            let (library, file) = try await Task.detached(priority: .utility) { try generate() }.value
            guard !done else { return }
            let live = try await Player.open(library, output: meter)
            guard !done else { return }
            defer { live.pause() }
            player = live
            await live.add([file])
            guard !done else { return }
            guard live.tracks.count == 1, let track = live.tracks.first,
                  track.format.rate == 44100, track.format.bits == 16,
                  track.format.channels == 1, track.format.frames == 2_866_500 else {
                stop("import_failed"); return
            }
            for _ in 0..<32 { live.enqueue(track) }
            guard live.entries.count == 32, let first = live.entries.first,
                  Set(live.entries.map(\.id)).count == 32 else { stop("queue_failed"); return }
            while live.writing && !done {
                guard seconds(launch) < 20 else { stop("save_timeout"); return }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !done, checkResources() else { return }
            guard scene == .active, !live.saveFailed else { stop("setup_incomplete"); return }
            live.installControls()
            live.select(first.id)
            while !done {
                guard seconds(launch) < 30 else { stop("start_timeout"); return }
                if live.phase == .playing {
                    live.sample()
                    if live.position > 0.01 { break }
                } else if live.phase != .preparing { stop("start_failed"); return }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !done else { return }
            phase = .waiting
            ready = .now
            heading = "Playing silent audio"
            message = "Lock the phone with the side button or switch to another app. " +
                "Leave MPX in the background for 31 minutes. Returning early ends this test."
            guard log("status=partial event=playing background_window_s=120") else { stop("log_failed"); return }
            while !done {
                sample(live)
                if !done { try await Task.sleep(for: .milliseconds(500)) }
            }
        } catch {
            stop(Task.isCancelled ? "cancelled" : "local_operation_failed")
        }
    }
}

@main @MainActor
struct MPX: App {
    @ViewState private var trial = Trial()
    @Environment(\.scenePhase) private var scene
    var body: some Scene {
        WindowGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("MPX").font(.title.bold())
                    Text("BACKGROUND PLAYBACK").font(.caption.bold()).tracking(2).foregroundStyle(.orange)
                    Text(trial.heading).font(.largeTitle.bold())
                    Text(trial.message).font(.title3)
                    if trial.waiting {
                        Text("Enter background within \(trial.remaining) s").font(.headline.monospacedDigit())
                    }
                    if !trial.done {
                        Button("Stop test", role: .destructive) { trial.cancel() }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    Text("Synthetic silence only. App state cannot establish whether the screen is locked.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(24)
            }
            .preferredColorScheme(.dark)
            .onChange(of: scene) { _, value in trial.sceneChanged(value) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                trial.memoryWarning()
            }
            .task { await trial.run(scene: scene) }
        }
    }
}
#endif
