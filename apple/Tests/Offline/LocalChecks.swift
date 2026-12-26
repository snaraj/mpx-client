import Foundation

// Test-only snapshot edits. This exercises persistence and media isolation,
// without adding library-editing commands to the player.
enum LocalChecks {
    private enum Failure: Error { case isolation, audio, snapshot, quota, removal, revival, localIO }

    static func run() throws -> String {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        } catch { throw Failure.isolation }
        do {
            let result = try check(Library(folder: root))
            try manager.removeItem(at: root)
            return result
        } catch {
            try? manager.removeItem(at: root)
            throw (error as? Failure) ?? Failure.localIO
        }
    }

    private static func check(_ library: Library) throws -> String {
        let manager = FileManager.default
        let writer = try Library.Writer(library)
        let source = library.folder.appendingPathComponent("Synthetic.wav")
        let audio = silence()
        try audio.write(to: source, options: .withoutOverwriting)
        let size = Int64(audio.count)
        let first = try library.copy(source, available: Library.quota)
        let second = try library.copy(source, available: Library.quota - size)
        let a = library.file(first.id), b = library.file(second.id)
        guard first.id != second.id, first.format == second.format,
              first.format.channels == 2, first.format.bits == 16, first.format.rate == 44_100,
              first.format.frames == 132_300, first.bytes == size, second.bytes == size
        else { throw Failure.audio }

        func exact(_ paths: [URL]) throws {
            for path in paths {
                let attributes = try manager.attributesOfItem(atPath: path.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
                      try Data(contentsOf: path) == audio else { throw Failure.audio }
            }
        }
        func persist(_ state: Snapshot) throws -> Snapshot {
            try writer.save(state)
            guard let saved = try library.restore(), saved == state else { throw Failure.snapshot }
            return saved
        }
        try exact([source, a, b])
        let initial = try persist(Snapshot(version: 1, tracks: [first, second],
                                           order: [1, 2, 1, 1, 2, 1], index: 4, position: 0.75))
        let prior = try Data(contentsOf: library.state)
        let entries = try manager.contentsOfDirectory(atPath: library.folder.path).sorted()
        do {
            _ = try library.copy(source, available: size - 1)
            throw Failure.quota
        } catch LocalError.size {}
        guard try library.restore() == initial, try Data(contentsOf: library.state) == prior,
              try manager.contentsOfDirectory(atPath: library.folder.path).sorted() == entries
        else { throw Failure.quota }

        let edited = Track(id: first.id, title: "Quiet Study", artist: first.artist,
                           album: first.album, format: first.format, bytes: first.bytes)
        let playlist = try persist(Snapshot(version: 1, tracks: [edited, second], order: initial.order,
                                            index: initial.index, position: initial.position))
        guard playlist.tracks[0].title != first.title, let index = playlist.index,
              playlist.order[index] == 2 else { throw Failure.snapshot }
        try exact([source, a, b])

        // Keep the second occurrence of track 2 selected as it becomes track 1.
        let kept = playlist.order.indices.filter { playlist.order[$0] != 1 }
        let reduced = try persist(Snapshot(version: 1, tracks: [second],
                                           order: kept.map { playlist.order[$0] - 1 },
                                           index: kept.firstIndex(of: index), position: playlist.position))
        guard reduced.order == [1, 1], reduced.index == 1, reduced.position == 0.75,
              reduced.tracks == [second] else { throw Failure.removal }
        try manager.removeItem(at: a)
        guard !manager.fileExists(atPath: a.path), try library.restore() == reduced
        else { throw Failure.removal }
        try exact([source, b])

        // Reimport through the real probe, then restore the saved UUID and title.
        let revived = try library.copy(source, available: Library.quota - size)
        guard revived.id != first.id, revived.id != second.id, revived.format == first.format,
              revived.bytes == size else { throw Failure.revival }
        try manager.moveItem(at: library.file(revived.id), to: a)
        try exact([source, a, b])
        let restored = try persist(playlist)
        guard restored.order == [1, 2, 1, 1, 2, 1], restored.index == 4, restored.position == 0.75,
              restored.tracks == [edited, second],
              try manager.contentsOfDirectory(atPath: library.folder.path).sorted() == entries
        else { throw Failure.revival }
        try exact([source, a, b])
        return "copies=2 quota_rejections=1 title_edits=1 removed_entries=\(playlist.order.count - kept.count) " +
               "revived_copies=1 restored_entries=\(restored.order.count) selected_index=4 exact_files=3"
    }

    private static func silence() -> Data {
        let payload: UInt32 = 44_100 * 3 * 4
        var wave = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { wave.append(contentsOf: $0) }
        }
        put(payload + 36)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(2))
        put(UInt32(44_100))
        put(UInt32(176_400))
        put(UInt16(4))
        put(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        put(payload)
        wave.append(Data(count: Int(payload)))
        return wave
    }
}
