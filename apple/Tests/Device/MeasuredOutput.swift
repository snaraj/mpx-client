import Foundation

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

    init(_ output: any PlaybackOutput) { self.output = output }

    private func record(_ event: Event) {
        guard events.count < 8 else { overflow = true; return }
        events.append(event)
    }

    var position: Double? { output.position }

    func stop(discardGraph: Bool) { output.stop(discardGraph: discardGraph) }

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void) {
        record(.requested(format.bits, seconds))
        output.play(path: path, format: format, seconds: seconds) { [weak self] event in
            switch event {
            case .started: self?.record(.started)
            case .ended: self?.record(.ended)
            case .failed: self?.record(.failed)
            }
            notify(event)
        }
    }

    func matches(_ expected: [Event]) -> Bool { !overflow && events == expected }
}
