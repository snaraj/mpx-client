import Darwin
import Dispatch

// Conversion only. No file access, audio session, mixer or hardware output.
@main
struct PCMThroughput {
    private typealias Planes = UnsafePointer<UnsafeMutablePointer<Float>>
    private typealias Converter = ([UInt8], Int, Int, Int, Planes) -> Void
    private static let warmups = 4
    private static let trials = 60

    // The scalar loop from Decoder.next at 1dc0777, including array indexing.
    @inline(never)
    private static func scalar(_ bytes: [UInt8], _ count: Int, _ channels: Int, _ width: Int, _ output: Planes) {
        for frame in 0..<Int(count) {
            for channel in 0..<channels {
                let offset = (frame * channels + channel) * width
                var value = Int32(bytes[offset + width - 1]) << 24
                value |= Int32(bytes[offset + width - 2]) << 16
                if width == 3 { value |= Int32(bytes[offset]) << 8 }
                output[channel][frame] = Float(value) / 2147483648
            }
        }
    }

    @inline(never)
    private static func planar(_ bytes: [UInt8], _ count: Int, _ channels: Int, _ width: Int, _ output: Planes) {
        let converted = bytes.withUnsafeBufferPointer {
            mpx_pcm_planar($0.baseAddress, UInt32(count * channels * width), UInt16(width * 8), UInt32(count),
                           output[0], channels == 2 ? output[1] : nil)
        }
        precondition(converted)
    }

    private static func withOutput(frames: Int, planes: Int,
                                   _ run: (Planes, UnsafeMutableBufferPointer<Float>) -> Void) {
        var storage = [Float](repeating: 0, count: frames * planes)
        storage.withUnsafeMutableBufferPointer { samples in
            let pointers = (0..<planes).map { samples.baseAddress!.advanced(by: $0 * frames) }
            pointers.withUnsafeBufferPointer { run($0.baseAddress!, samples) }
        }
    }

    private static func benchmark(frames: Int, channels: Int, bits: Int, raw: inout [String]) {
        let blocks = frames == 4410 ? 32 : 8
        let width = bits / 8
        let bytes = frames * channels * width
        var seed: UInt64 = 341
        let input = (0..<blocks).map { _ in
            (0..<bytes).map { _ -> UInt8 in
                seed = (seed * 48_271) % 2_147_483_647
                return UInt8(truncatingIfNeeded: seed >> 12)
            }
        }
        let key = "\(frames),\(channels),\(bits),\(blocks)"
        var swiftNS = [Double](), rustNS = [Double]()
        withOutput(frames: frames, planes: channels * blocks) { reference, a in
            withOutput(frames: frames, planes: channels * blocks) { candidate, b in
                // Each block gets disjoint planes. Different sentinels catch
                // skipped writes. Observe every output bit outside the clock.
                func clear() {
                    for i in a.indices {
                        a[i] = .nan
                        b[i] = .infinity
                    }
                }
                func check() {
                    precondition(memcmp(a.baseAddress!, b.baseAddress!, a.count * MemoryLayout<Float>.stride) == 0,
                                 "PCM conversion differs for \(key)")
                }
                func batch(_ convert: Converter, _ output: Planes, _ shift: Int) -> Double {
                    let start = DispatchTime.now().uptimeNanoseconds
                    for block in 0..<blocks {
                        convert(input[(block + shift) % blocks], frames, channels, width,
                                output.advanced(by: block * channels))
                    }
                    return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(blocks)
                }
                clear()
                for block in 0..<blocks {
                    scalar(input[block], frames, channels, width, reference.advanced(by: block * channels))
                    planar(input[block], frames, channels, width, candidate.advanced(by: block * channels))
                }
                check()
                for i in 0..<(warmups + trials) {
                    clear()
                    let baseline, current: Double
                    if i.isMultiple(of: 2) {
                        baseline = batch(scalar, reference, i)
                        current = batch(planar, candidate, i)
                    } else {
                        current = batch(planar, candidate, i)
                        baseline = batch(scalar, reference, i)
                    }
                    check()
                    guard i >= warmups else { continue }
                    swiftNS.append(baseline)
                    rustNS.append(current)
                }
            }
        }
        for i in swiftNS.indices {
            let first = (i + warmups).isMultiple(of: 2) ? "swift" : "rust"
            raw.append("\(key),\(i + 1),\(first),\(swiftNS[i]),\(rustNS[i])")
        }
        print("\(key),\(trials),\(summary(swiftNS)),\(summary(rustNS))")
    }

    // Median of the middle pair, nearest-rank quartiles and p95.
    // Count upper outliers above Q3 + 1.5 IQR. Keep all trials.
    private static func summary(_ samples: [Double]) -> String {
        let sorted = samples.sorted()
        let half = sorted.count / 2
        let median = (sorted[half - 1] + sorted[half]) / 2
        func rank(_ percent: Int) -> Double { sorted[(sorted.count * percent + 99) / 100 - 1] }
        let fence = rank(75) + 1.5 * (rank(75) - rank(25))
        let outliers = sorted.filter { $0 > fence }.count
        return "\(median),\(rank(95)),\(rank(100)),\(outliers)"
    }

    static func main() {
        var raw = [String]()
        let key = "frames,channels,bits,blocks_per_batch"
        print(key + ",trials,swift_median_ns_block,swift_p95_ns_block,swift_max_ns_block,swift_upper_outliers,"
              + "rust_median_ns_block,rust_p95_ns_block,rust_max_ns_block,rust_upper_outliers")
        for frames in [4410, 19200] {
            for channels in [1, 2] {
                for bits in [16, 24] {
                    benchmark(frames: frames, channels: channels, bits: bits, raw: &raw)
                }
            }
        }
        if CommandLine.arguments.contains("--raw") {
            print(key + ",trial,first,swift_ns_block,rust_ns_block")
            for row in raw { print(row) }
        }
    }
}
