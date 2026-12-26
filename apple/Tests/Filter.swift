// Baseline for the actual Shelf predicate. No files from a listener are used.
import Foundation

@main
struct Filter {
    @MainActor static func main() throws {
        let sizes = [500, 1_000, 100_000, 150_000, 250_000, 500_000, 1_000_000]
        let format = try JSONDecoder().decode(Format.self, from:
            Data(#"{"frames":441000,"rate":44100,"channels":2,"bits":16}"#.utf8))
        let trials = 20
        print("albums,trials,failures,cold_ms,p50_ms,p95_ms,worst_ms")
        for count in sizes {
            // One row per album, a single matching release at the end. Size
            // preparation and rendering are separate from the filtering cost.
            let catalog = (0..<count).map { i in
                Track(id: UUID(), title: "Song \(i)", artist: "Artist \(i % 173)",
                      album: i == count - 1 ? "Last needle" : "Release \(i)",
                      format: format, bytes: 1_764_044)
            }
            var failures = 0
            var samples: [Double] = []
            for _ in 0...trials {
                let before = ContinuousClock.now
                let matches = catalog.filter { $0.matches("needle") }
                let elapsed = before.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                if matches.count != 1 || matches.first?.id != catalog.last?.id { failures += 1 }
            }
            let first = samples.removeFirst()
            samples.sort()
            let results = [first, samples[9], samples[18], samples[19]]
            print("\(count),\(trials),\(failures)," + results.map { String(format: "%.3f", $0) }.joined(separator: ","))
            if failures > 0 { throw LocalError.format }
        }
    }
}
