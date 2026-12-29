import Foundation

nonisolated func trialFits(_ rows: Int, process: Int, simulatorFree: Int? = nil) -> Bool {
    guard (0...1_000_000).contains(rows) else { return false }
    let reserve = 192 * 1024 * 1024 + rows * 256
    if let free = simulatorFree {
        return free > reserve && (process == 0 || process > reserve)
    }
    return process > reserve
}

// Test-only event evidence. A queue change or a remote Next is not proof of
// a natural finish. Keep a bounded history of the actual adapter callbacks.
@MainActor
final class MeasuredOutput: PlaybackOutput {
    enum Event: Equatable {
        case requested(UInt16, Double), started, ended, failed
    }
    private let output: any PlaybackOutput
    private var events: [Event] = []
    private var overflow = false
    private var lastFile: URL?
    private var requested: ContinuousClock.Instant?
    private var started: ContinuousClock.Instant?

    init(_ output: any PlaybackOutput) { self.output = output }

    private func record(_ event: Event) {
        guard events.count < 8 else { overflow = true; return }
        events.append(event)
    }

    var position: Double? { output.position }

    func stop(discardGraph: Bool) { output.stop(discardGraph: discardGraph) }

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        requested = .now
        lastFile = path
        started = nil
        record(.requested(format.bits, seconds))
        output.play(path: path, format: format, seconds: seconds) { [weak self] event in
            switch event {
            case .started:
                self?.started = .now
                self?.record(.started)
            case .ended: self?.record(.ended)
            case .failed: self?.record(.failed)
            }
            notify(event)
        }
    }

    func matches(_ expected: [Event]) -> Bool { !overflow && events == expected }

    // Measure two commands in a separate silent A-B-A queue. Never time the
    // intentional playback leading up to a natural end as a skip.
    static func manualNext(_ files: [URL]) async throws -> [String] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let library = Library(folder: root)
        let meter = MeasuredOutput(Output())
        let player = try await Player.open(library, output: meter)
        defer { player.pause() }
        await player.add(files)
        guard player.tracks.map({ $0.format.bits }) == [16, 24] else { throw LocalError.file }
        let order = [player.tracks[0], player.tracks[1], player.tracks[0]]
        for track in order { player.enqueue(track) }
        let entries = player.entries
        guard entries.map(\.track) == order, entries[0].id != entries[2].id else { throw LocalError.output }
        var results: [String] = []
        var expected: [Event] = []
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            let begin = ContinuousClock.now
            if i == 0 { player.select(entry.id) }
            else { player.apply(.next, receivedAt: begin) }
            let selected = ContinuousClock.now
            guard player.current == entry else { throw LocalError.output }
            while player.phase != .playing || (meter.position ?? 0) <= 0 {
                guard player.current == entry, player.phase != .unavailable,
                      begin.duration(to: .now) < .seconds(3) else { throw LocalError.output }
                try await Task.sleep(for: .milliseconds(2))
            }
            let cursor = ContinuousClock.now
            expected += [.requested(entry.track.format.bits, 0), .started]
            guard begin.duration(to: cursor) < .seconds(3),
                  player.current == entry, meter.matches(expected),
                  meter.lastFile == library.file(entry.track.id),
                  let request = meter.requested, let start = meter.started,
                  begin <= request, request <= start, start <= cursor else { throw LocalError.output }
            func microseconds(_ time: ContinuousClock.Instant) -> Int64 {
                let value = begin.duration(to: time).components
                return value.seconds * 1_000_000 + value.attoseconds / 1_000_000_000_000
            }
            results.append("action=\(i == 0 ? "select" : "manual_next") occurrence=\(i + 1) " +
                           "bits=\(entry.track.format.bits) rate=\(entry.track.format.rate) " +
                           "handler_us=\(microseconds(selected)) request_us=\(microseconds(request)) " +
                           "started_us=\(microseconds(start)) cursor_seen_us=\(microseconds(cursor))")
        }
        player.pause()
        let end = ContinuousClock.now
        while player.writing {
            guard end.duration(to: .now) < .seconds(3) else { throw LocalError.file }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard !player.saveFailed else { throw LocalError.file }
        return results
    }
}
