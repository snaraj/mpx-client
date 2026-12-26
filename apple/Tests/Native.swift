import AVFoundation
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

@main @MainActor
struct Native {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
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
        let silent = wave(16, silent: true)
        let items = try ["Still Water", "Quiet Roads", "Last Light", "Cloud Study", "Night Window"].map { name in
            let url = root.appendingPathComponent(name + ".wav")
            try silent.write(to: url)
            return try library.copy(url, available: Library.quota)
        }
        let invalid = Snapshot(version: 1, tracks: items, order: [1, 6], index: 0, position: 0)
        reject { try Library.Writer(library).save(invalid) }
        let valid = Snapshot(version: 1, tracks: items, order: [1, 1, 2], index: 1, position: 0.25)
        try Library.Writer(library).save(valid)
        try await verifyExclusiveAccess(root)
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
            try await capture(Shelf(player: preview), "shelf")
            try await capture(Shelf(player: preview, showQueue: true), "queue")
            try await capture(Shelf(player: preview).details(tracks[1]), "details")
            try await capture(Shelf(player: preview), "compact", 320, 570)
            try await capture(Shelf(player: preview).dynamicTypeSize(.accessibility2), "accessible", 320, 570)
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
