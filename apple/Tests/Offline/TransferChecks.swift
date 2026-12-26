import CryptoKit
import Foundation

/// Test-only restart exercise. Use one new, empty, private directory for
/// begin and pass the same directory to finish after a real process restart.
enum TransferChecks {
    private enum Failure: Error {
        case directory, io, checkpoint, damagedPrefix, rejectedFrame, publication, unexpectedAcceptance
    }

    private static let chunk = 262_144
    private static let boundary = 2 * chunk
    private static let partial = 4_096
    private static let track = "0123456789abcdef0123456789abcdef"

    static func begin(in root: URL) throws -> String {
        try run(in: root, starting: true)
    }

    static func finish(in root: URL) throws -> String {
        try run(in: root, starting: false)
    }

    private static func run(in root: URL, starting: Bool) throws -> String {
        let start = ContinuousClock.now
        do {
            guard root.isFileURL else { throw Failure.directory }
            let properties = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard properties.isDirectory == true, properties.isSymbolicLink == false else { throw Failure.directory }
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            let expected: Set<String> = starting ? [] : ["audio.wav", "checkpoint", "frames"]
            guard Set(names) == expected else { throw Failure.directory }

            let wav = silence(seconds: 4)
            let prior = silence(seconds: 1)
            let digest = hash(wav)
            let first = frame(wav, digest, 0)
            let second = frame(wav, digest, chunk)
            let last = frame(wav, digest, boundary)
            let committed = first + second
            let checkpoint = Data("""
            MPX1-v1 \(track) \(digest) \(wav.count) \(chunk) \(boundary) \(committed.count) \(hash(committed))\n
            """.utf8)
            let current = root.appendingPathComponent("audio.wav")
            let journal = root.appendingPathComponent("frames")
            let marker = root.appendingPathComponent("checkpoint")
            let candidate = root.appendingPathComponent("candidate.wav")

            func elapsed() -> Int64 {
                let t = start.duration(to: .now).components
                return t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000
            }

            // Recovery trusts only the independently generated fixture. No
            // path, length or offset is derived from the checkpoint on disk.
            func resume(_ saved: Data, _ prefix: Data) throws -> WaveSeries {
                guard saved == checkpoint else { throw Failure.checkpoint }
                guard prefix.count == committed.count, hash(prefix) == hash(committed) else {
                    throw Failure.damagedPrefix
                }
                guard var series = WaveSeries(track: track, sha256: digest, total: wav.count, chunk: chunk) else {
                    throw Failure.rejectedFrame
                }
                var remaining = prefix
                for _ in 0..<2 {
                    guard let request = series.request, remaining.count >= request.frameBytes else {
                        throw Failure.rejectedFrame
                    }
                    series.receive(remaining.prefix(request.frameBytes), for: request)
                    remaining = remaining.dropFirst(request.frameBytes)
                }
                guard remaining.isEmpty, series.data == nil, series.request?.frameBytes == last.count else {
                    throw Failure.rejectedFrame
                }
                return series
            }

            if starting {
                _ = try resume(checkpoint, committed)
                try prior.write(to: current, options: .withoutOverwriting)
                try committed.write(to: journal, options: .withoutOverwriting)
                try checkpoint.write(to: marker, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: journal)
                defer { try? handle.close() }
                guard try handle.seekToEnd() == committed.count else { throw Failure.io }
                try handle.write(contentsOf: last.prefix(partial))
                try handle.synchronize()
                guard try read(current, count: prior.count) == prior else { throw Failure.publication }
                return "transfer begin frames=2 payload=\(boundary) partial=\(partial) prior=\(prior.count) ms=\(elapsed())"
            }

            let saved = try read(marker, count: checkpoint.count)
            let journalBytes = try read(journal, count: committed.count + partial)
            let prefix = journalBytes.prefix(committed.count)
            let interrupted = journalBytes.dropFirst(committed.count)
            guard try read(current, count: prior.count) == prior else { throw Failure.publication }
            _ = try resume(saved, prefix)

            func publish(_ saved: Data, _ prefix: Data, _ reply: Data) throws {
                var series = try resume(saved, prefix)
                guard let request = series.request else { throw Failure.rejectedFrame }
                series.receive(reply, for: request)
                guard let finished = series.data, finished == wav else { throw Failure.rejectedFrame }
                try finished.write(to: candidate, options: .withoutOverwriting)
                guard try read(candidate, count: wav.count) == wav,
                      try read(current, count: prior.count) == prior,
                      rename(candidate.path, current.path) == 0,
                      try read(current, count: wav.count) == wav else { throw Failure.publication }
            }

            func decline(_ error: Failure, _ marker: Data, _ prefix: Data, _ reply: Data) throws {
                do {
                    try publish(marker, prefix, reply)
                    throw Failure.unexpectedAcceptance
                } catch let observed as Failure where observed == error {
                    guard try read(current, count: prior.count) == prior else { throw Failure.publication }
                }
            }

            for field in [track, digest] {
                guard let range = saved.range(of: Data(field.utf8)) else { throw Failure.checkpoint }
                var changed = saved
                changed[range.lowerBound] = changed[range.lowerBound] == 48 ? 49 : 48
                try decline(.checkpoint, changed, prefix, last)
            }
            var damaged = prefix
            damaged[100] ^= 1
            try decline(.damagedPrefix, saved, damaged, last)
            try decline(.rejectedFrame, saved, prefix, interrupted)
            try decline(.rejectedFrame, saved, prefix, Data("{\"error\":\"changed\",\"ok\":false}\n".utf8))
            var corrupt = last
            corrupt[100] ^= 1
            try decline(.rejectedFrame, saved, prefix, corrupt)
            try publish(saved, prefix, last)
            return "transfer finish resumed=\(boundary) discarded=\(partial) fetched=\(wav.count - boundary) negatives=6 prior=exact verified=\(wav.count) ms=\(elapsed())"
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.io
        }
    }

    private static func read(_ file: URL, count: Int) throws -> Data {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.io }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size == count,
              let bytes = try input.read(upToCount: count + 1), bytes.count == count
            else { throw Failure.io }
        return bytes
    }

    private static func silence(seconds: Int) -> Data {
        func little(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) } }
        let size = seconds * 176_400
        var wav = Data("RIFF".utf8) + little(size + 36) + Data("WAVEfmt ".utf8)
        wav += little(16) + Data([1, 0, 2, 0]) + little(44_100) + little(176_400)
        wav += Data([4, 0, 16, 0]) + Data("data".utf8) + little(size)
        wav.append(Data(repeating: 0, count: size))
        return wav
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func frame(_ wav: Data, _ digest: String, _ offset: Int) -> Data {
        let payload = wav.dropFirst(offset).prefix(chunk)
        var bytes = Data([0, 77, 80, 88])
        bytes += withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) }
        bytes.append(payload)
        bytes.append(contentsOf: """
        {"ok":true,"result":{"mime":"audio/wav","offset":\(offset),"sha256":"\(digest)","size":\(wav.count),"track":"\(track)"}}\n
        """.utf8)
        return bytes
    }
}
