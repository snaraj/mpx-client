import CryptoKit
import Foundation

enum WaveSeriesTests {
    static let track = "000000000000000000000000000000af"
    static let size = 705_644

    static func silence(_ bytes: Int) -> Data {
        var wav = Data("RIFF".utf8)
        func append(_ value: Int) {
            for shift in [0, 8, 16, 24] { wav.append(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        append(bytes - 8)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        wav.append(contentsOf: [16, 0, 0, 0, 1, 0, 2, 0, 68, 172, 0, 0, 16, 177, 2, 0, 4, 0, 16, 0])
        wav.append(contentsOf: "data".utf8)
        append(bytes - 44)
        wav.append(Data(repeating: 0, count: bytes - 44))
        return wav
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func frame(_ data: Data, digest: String, offset: Int, count: Int) -> Data {
        var reply = Data([0, 77, 80, 88])
        for shift in [24, 16, 8, 0] { reply.append(UInt8(truncatingIfNeeded: count >> shift)) }
        reply.append(data.dropFirst(offset).prefix(count))
        let trailer = "{\"ok\":true,\"result\":{\"mime\":\"audio/wav\",\"offset\":\(offset),\"sha256\":\"\(digest)\",\"size\":\(data.count),\"track\":\"\(track)\"}}\n"
        reply.append(contentsOf: trailer.utf8)
        return reply
    }

    static func valid(_ wav: Data, chunk: Int) {
        let digest = hash(wav)
        var series = WaveSeries(track: track, sha256: digest, total: wav.count, chunk: chunk)!
        for offset in stride(from: 0, to: wav.count, by: chunk) {
            let count = min(chunk, wav.count - offset)
            let request = series.request!
            let expected = "{\"count\":\(count),\"offset\":\(offset),\"op\":\"read_binary\",\"protocol\":1,\"sha256\":\"\(digest)\",\"track\":\"\(track)\"}\n"
            precondition(request.wire == Data(expected.utf8))
            precondition(series.state == .awaitingFrame && series.data == nil && request === series.request)
            let reply = frame(wav, digest: digest, offset: offset, count: count)
            precondition(request.frameBytes == reply.count)
            series.receive((Data([90]) + reply).dropFirst(), for: request)
        }
        precondition(series.request == nil && series.state == .complete && series.data == wav)
    }

    static func rejected(_ series: WaveSeries) {
        precondition(series.request == nil && series.state == .rejected && series.data == nil)
    }

    static func invalidFrames(_ wav: Data) {
        let digest = hash(wav)
        let good = frame(wav, digest: digest, offset: 0, count: wav.count)
        func reject(_ bytes: Data) {
            var series = WaveSeries(track: track, sha256: digest, total: wav.count)!
            let original = series.request!
            series.receive(bytes, for: original)
            rejected(series)
            series.receive(good, for: original)
            rejected(series)
        }
        for i in good.indices {
            reject(good.prefix(i))
            var changed = good
            changed[i] ^= 1
            reject(changed)
        }
        reject(good + good)
        reject(good + Data([10]))
        reject(Data("{\"error\":\"changed\",\"ok\":false}\n".utf8))
        let other = String(repeating: "0", count: 64)
        var wrongDigest = WaveSeries(track: track, sha256: other, total: wav.count)!
        wrongDigest.receive(frame(wav, digest: other, offset: 0, count: wav.count), for: wrongDigest.request!)
        rejected(wrongDigest)
        for index in [0, 22, 24, 34, 40, 44] {
            var changed = wav
            changed[index] ^= 1
            let matching = hash(changed)
            var bad = WaveSeries(track: track, sha256: matching, total: wav.count)!
            bad.receive(frame(changed, digest: matching, offset: 0, count: wav.count), for: bad.request!)
            rejected(bad)
        }
    }

    static func lifetime(_ wav: Data) {
        let digest = hash(wav)
        let first = frame(wav, digest: digest, offset: 0, count: 24)
        let last = frame(wav, digest: digest, offset: 24, count: 24)
        func fresh() -> WaveSeries { WaveSeries(track: track, sha256: digest, total: 48, chunk: 24)! }
        var series = fresh()
        let stale = series.request!
        series.receive(first, for: stale)
        precondition(series.state == .awaitingFrame && series.data == nil)
        let current = series.request!
        var cancelled = series
        cancelled.cancel()
        cancelled.receive(last, for: current)
        rejected(cancelled)
        var wrongOffset = series
        wrongOffset.receive(first, for: current)
        rejected(wrongOffset)
        var other = fresh()
        other.receive(first, for: stale)
        rejected(other)
        series.receive(last, for: stale)
        rejected(series)
    }

    static func run() {
        let wav = silence(size)
        let digest = hash(wav)
        for value in [0, 44, 47, 49, -1, 4_194_308, Int.max] {
            precondition(WaveSeries(track: track, sha256: digest, total: value) == nil)
        }
        for value in [Int.min, 0, 1_048_577, Int.max] {
            precondition(WaveSeries(track: track, sha256: digest, total: size, chunk: value) == nil)
        }
        for value in ["", track.uppercased(), track + "a", String(track.dropFirst()) + "-"] {
            precondition(WaveSeries(track: value, sha256: digest, total: size) == nil)
        }
        for value in ["", digest.uppercased(), digest + "a", String(digest.dropFirst()) + "g"] {
            precondition(WaveSeries(track: track, sha256: value, total: size) == nil)
        }
        let small = silence(48)
        valid(small, chunk: 1)
        valid(wav, chunk: size)
        valid(wav, chunk: 262_144)
        valid(silence(4_194_304), chunk: 1_048_576)
        invalidFrames(small)
        lifetime(small)
        print("Passed one and three-frame 4s silence, 1-byte ranges, 4 MiB limit, every short-frame cut and byte mutation, stale/cancelled and mismatching fixtures.")
    }
}
