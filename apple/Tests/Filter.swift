import Foundation

@main
struct Filter {
    private static func ms(_ before: ContinuousClock.Instant) -> Double {
        let time = before.duration(to: .now).components
        return Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15
    }

    private static func decimal(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    @MainActor static func main() throws {
        let format = try JSONDecoder().decode(Format.self, from:
            Data(#"{"frames":441000,"rate":44100,"channels":2,"bits":16}"#.utf8))
        try checkParity(format)
        if CommandLine.arguments.contains("--parity-only") { return }
        let trials = 20
        print("albums,query,matches,trials,failures,prepare_ms,index_bytes,cold_ms,p50_ms,p95_ms,worst_ms")
        for count in [500, 1_000, 100_000, 150_000, 250_000, 500_000, 1_000_000] {
            let rows = (0..<count).map { i in
                Track(id: UUID(), title: "Song \(i)", artist: "Artist \(i % 173)",
                      album: i == count - 1 ? "Last needle" : "Release \(i)",
                      format: format, bytes: 1_764_044)
            }
            let before = ContinuousClock.now
            let catalog = TrackCatalog(rows)
            let prepare = ms(before)
            var queries = ["needle"]
            if count == 1_000 { queries += ["NÉEDLE", "So", "song"] }
            if count == 1_000_000 { queries += ["absent", "SONG 902184", "Artist 172"] }
            for query in queries {
                // Compute the broad-query oracle once outside all timed trials.
                let expected = query == "needle" ? [rows[count - 1]] : rows.filter { $0.matches(query) }
                var failures = 0
                var samples: [Double] = []
                for _ in 0...trials {
                    let start = ContinuousClock.now
                    let matches = catalog.filter(query)
                    samples.append(ms(start))
                    if matches != expected { failures += 1 }
                }
                let first = samples.removeFirst()
                samples.sort()
                let results = [first, samples[9], samples[18], samples[19]].map(decimal).joined(separator: ",")
                print("\(count),\(query),\(expected.count),\(trials),\(failures),\(decimal(prepare)),\(catalog.indexBytes),\(results)")
                if failures > 0 { throw LocalError.format }
            }
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw LocalError.output }
        print("Peak process RSS (bytes): \(usage.ru_maxrss)")
    }

    static func checkParity(_ format: Format) throws {
        let fields = ["Needle", "NEEDLE", "Needle", "nee", "dle", " ", "  a   b", "song 100", "song 09",
                      "Beyoncé", "Beyonce\u{301}", "Straße", "ẞ", "İstanbul", "ı", "São Paulo",
                      "ＲＥＬＥＡＳＥ", "Æther", "Γειά", "東京", "🎧", "a\u{200B}bc", "漢字", "ﬁlm",
                      "foo-bar!", "ab\tcd", "ab\u{0}cd", "x＿y", "rock’n’roll", "123  456", "z9z"]
        var catalog = TrackCatalog()
        for (i, value) in fields.enumerated() {
            catalog.append(Track(id: UUID(), title: value, artist: i % 3 == 0 ? "Artist \(i)" : nil,
                                 album: i % 2 == 0 ? nil : fields[i - 1], format: format, bytes: 1_764_044))
        }
        var queries = fields + ["", "a", "ee", "eEd", "ARtIst", "  ", "Release", "beyonce", "sao",
            "STRASSE", "istanbul", "i", "abc", "film", "a b", "ab cd", "100", "009", "9", "art", "👩🏽‍🚀"]
        let alphabet = Array("abcdABCDE iI 0129".utf8)
        var seed: UInt64 = 341
        for i in 0..<128 {
            let bytes: [UInt8] = (0..<18).map { _ in
                seed = (seed &* 48_271) % 2_147_483_647
                return alphabet[Int(seed) % alphabet.count]
            }
            let value = String(decoding: bytes, as: UTF8.self)
            let title = i % 3 == 0 ? value : "Safe title"
            catalog.append(Track(id: UUID(), title: title, artist: i % 3 == 1 ? value : nil,
                                 album: i % 3 == 2 ? value : nil, format: format, bytes: 1_764_044))
            queries.append(String(value.dropFirst(i % 10).prefix(3 + i % 6)).uppercased())
        }
        for query in queries {
            let oracle = catalog.tracks.filter { $0.matches(query) }
            guard catalog.filter(query) == oracle, TrackCatalog(catalog.tracks).filter(query) == oracle
                else { throw LocalError.format }
        }
        let language = Locale.current.language.languageCode?.identifier ?? "unknown"
        print("Parity (\(language)) passed for \(queries.count) query cases, rebuilt and append-only catalogs.")
    }
}
