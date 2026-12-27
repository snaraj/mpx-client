import AudioToolbox
import Compression
import CryptoKit
import Foundation
import ImageIO

enum LocalError: Error {
    case file, size, format, session, output, busy, uncertainCommit
    case noSavedQueue, missingSavedCopy
}

struct Format: Codable, Equatable, Sendable {
    let frames: UInt64
    let rate: UInt32
    let channels: UInt16
    let bits: UInt16

    init(handle: UInt64) throws {
        frames = mpx_wave_frames(handle)
        rate = mpx_wave_rate(handle)
        channels = mpx_wave_channels(handle)
        bits = mpx_wave_bits(handle)
        guard valid else { throw LocalError.format }
    }

    init(layout: mpx_wave_layout) throws {
        frames = layout.frames
        rate = layout.rate
        channels = layout.channels
        bits = layout.bits
        guard frames > 0, supported,
              frames <= layout.binding.bytes / (UInt64(channels) * UInt64(bits / 8)) else { throw LocalError.format }
    }

    // A compressed recording's byte count cannot bound its PCM frame
    // count. Require a known FLAC STREAMINFO total and supported layout.
    init(flac: mpx_flac_layout) throws {
        frames = flac.frames
        rate = flac.rate
        channels = flac.channels
        bits = flac.bits
        guard (1..<(1 << 36)).contains(frames), channels == 2, supported else { throw LocalError.format }
    }

    var valid: Bool {
        frames > 0 && frames <= Library.maxBytes && supported
    }

    private var supported: Bool {
        (8000...192000).contains(rate)
            && (1...2).contains(channels) && [16, 24].contains(bits)
    }
    var seconds: Double { Double(frames) / Double(rate) }
    func startFrame(at seconds: Double) -> UInt64 {
        min(UInt64(max(0, seconds) * Double(rate)), frames - 1)
    }

    // Keep a sampled frame on its boundary when the quotient rounds
    // down. Arbitrary seek times still truncate in startFrame(at:).
    static func time(frame: UInt64, rate: UInt32) -> Double {
        let time = Double(frame) / Double(rate)
        return time * Double(rate) < Double(frame) ? time.nextUp : time
    }

    // Only correct exact samples returned by the output clock. Preserve
    // fractional user seeks and the endpoint without rounding them up.
    func sampledTime(_ cursor: Double) -> Double {
        guard cursor.isFinite, cursor > 0 else { return 0 }
        guard cursor < seconds else { return seconds }
        let frame = UInt64((cursor * Double(rate)).rounded())
        if frame < frames && Double(frame) / Double(rate) == cursor {
            return Self.time(frame: frame, rate: rate)
        }
        return cursor
    }

    var lastFrameSeconds: Double { Self.time(frame: frames - 1, rate: rate) }

    var summary: String { "\(bits)-bit PCM · \(rate) Hz · \(channels == 1 ? "Mono" : "Stereo")" }
}

struct Track: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let artist: String?
    let album: String?
    let format: Format
    let bytes: Int64

    // Use the checkpoint's per-field byte limit. Never silently truncate
    // a typed title or turn it into a path or an embedded tag.
    static func localTitle(_ draft: String) -> String? {
        guard draft.utf8.count <= 512,
              draft.rangeOfCharacter(from: .controlCharacters) == nil,
              draft.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let title = draft.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    func matches(_ text: String) -> Bool {
        text.isEmpty || [title, artist, album].contains { $0?.localizedStandardContains(text) == true }
    }
}

/// Keep each row and search signature aligned across edits and removals.
/// Never persist the index.
struct TrackCatalog: Sendable {
    private(set) var tracks: [Track]
    private typealias Mask = SIMD2<UInt64>
    private var masks: [Mask]

    init(_ tracks: [Track] = []) {
        self.tracks = tracks
        masks = tracks.map(Self.signature)
    }

    mutating func append(_ track: Track) {
        tracks.append(track)
        masks.append(Self.signature(track))
    }

    mutating func rename(_ track: Track, to draft: String) -> Bool {
        guard let title = Track.localTitle(draft), title != track.title,
              let index = tracks.firstIndex(of: track) else { return false }
        let updated = Track(id: track.id, title: title, artist: track.artist,
                            album: track.album, format: track.format, bytes: track.bytes)
        tracks[index] = updated
        masks[index] = Self.signature(updated)
        return true
    }

    mutating func remove(at index: Int) {
        tracks.remove(at: index)
        masks.remove(at: index)
    }

    var indexBytes: Int { masks.capacity * MemoryLayout<Mask>.stride }

    func filter(_ query: String) -> [Track] {
        if query.isEmpty { return tracks }
        let mask = Self.grams(query)
        guard mask != .zero, mask != Mask(repeating: .max), Locale.current.language.languageCode?.identifier == "en" else {
            return tracks.filter { $0.matches(query) }
        }
        var results: [Track] = []
        for index in masks.indices where masks[index] & mask == mask {
            let track = tracks[index]
            if track.matches(query) { results.append(track) }
        }
        return results
    }

    private static func signature(_ track: Track) -> Mask {
        grams(track.title) | grams(track.artist ?? "") | grams(track.album ?? "")
    }

    // In simple English ASCII text, a matching substring must include all
    // three- and four-byte runs in the query folded to the same case.
    // Hash collisions only add candidates. Other text sets every bit and
    // always reaches Foundation.
    private static func grams(_ text: String) -> Mask {
        var gram: UInt32 = 0
        var mask = Mask.zero
        for byte in text.utf8 {
            let lower: UInt8
            switch byte {
            case 65...90: lower = byte + 32
            case 32, 48...57, 97...122: lower = byte
            default: return Mask(repeating: .max)
            }
            gram = (gram << 8) | UInt32(lower)
            if gram >= 0x1_0000 {
                let triple = gram & 0x00ff_ffff
                mask[0] |= 1 << bucket(triple)
            }
            if gram >= 0x100_0000 {
                mask[1] |= 1 << bucket(gram)
            }
        }
        return mask
    }

    private static func bucket(_ value: UInt32) -> UInt32 {
        ((value ^ (value >> 13)) &* 0x85eb_ca6b) >> 26
    }
}

// The checkpoint never carries a path. Only a confirmed private copy and
// its optional artwork can be removed. File numbers can be reused and a
// mount's device number can change across restarts.
struct PendingRemoval: Codable, Equatable, Sendable {
    struct Identity: Codable, Equatable, Sendable {
        let inode: UInt64
        let birthSeconds, birthNanoseconds: Int
        let modifiedSeconds, modifiedNanoseconds: Int
        let bytes: Int64

        var valid: Bool {
            inode != 0 && birthSeconds > 0 && modifiedSeconds > 0 &&
                (0..<1_000_000_000).contains(birthNanoseconds) &&
                (0..<1_000_000_000).contains(modifiedNanoseconds)
        }
    }

    let id: UUID
    let wav: Identity
    let art: Identity?

    var valid: Bool {
        guard wav.valid, (44...Library.maxBytes).contains(wav.bytes) else { return false }
        guard let art else { return true }
        return art.valid && art.inode != wav.inode && (1...2_097_152).contains(art.bytes)
    }
}

struct Snapshot: Codable, Equatable, Sendable {
    let version: Int
    let tracks: [Track]
    // Track numbers are one-based. The selected index identifies one duplicate.
    let order: [UInt64]
    let index: Int?
    let position: Double
    var removal: PendingRemoval? = nil

    func validate() throws {
        // A version 1 reader must reject unfinished cleanup rather than
        // silently dropping its marker on the next normal checkpoint.
        if let removal {
            guard version == 2, removal.valid, !tracks.contains(where: { $0.id == removal.id })
            else { throw LocalError.session }
        } else if version != 1 { throw LocalError.session }
        guard tracks.count <= Library.maxTracks, order.count <= 500,
              Set(tracks.map(\.id)).count == tracks.count,
              tracks.allSatisfy({ $0.format.valid && (44...Library.maxBytes).contains($0.bytes)
                  && !$0.title.isEmpty && [$0.title, $0.artist, $0.album].allSatisfy {
                      ($0?.utf8.count ?? 0) <= 512
                  } }),
              tracks.reduce(Int64(0), { $0 + $1.bytes }) <= Library.quota,
              order.allSatisfy({ $0 > 0 && $0 <= tracks.count }),
              position.isFinite, position >= 0 else { throw LocalError.session }
        if let index {
            guard order.indices.contains(index),
                  position <= tracks[Int(order[index]) - 1].format.seconds else { throw LocalError.session }
        } else if position != 0 { throw LocalError.session }
    }
}

// The download host supplies this binding independently on every operation.
// A stored record alone cannot choose a server or map two byte-identical files.
struct SourcePlaylist: Codable, Equatable, Sendable {
    struct Copy: Codable, Equatable, Sendable {
        var id: String
        var uuid: UUID
    }
    var server: UInt64
    var library: String
    var id: String
    var revision: UInt64
    var digest: Data
    var copies: [Copy]

    // Swift String equality allows canonical Unicode equivalents. Validate
    // both sides before comparing identifiers, including replacement guards.
    fileprivate var valid: Bool {
        func identifier(_ text: String) -> Bool {
            (1...64).contains(text.utf8.count) && text.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        return server != 0 && identifier(library) && identifier(id) && revision < (1 << 53)
            && digest.count == 32 && (1...Library.maxTracks).contains(copies.count)
            && copies.allSatisfy { identifier($0.id) }
            && Set(copies.map(\.uuid)).count == copies.count
            && zip(copies, copies.dropFirst()).allSatisfy { $0.id < $1.id }
    }

    fileprivate func matches(_ record: Data) -> Bool {
        (1...70_000).contains(record.count) && valid && Data(SHA256.hash(data: record)) == digest
    }
}

struct Library: Sendable {
    static let maxTracks = 500
    static let maxBytes: Int64 = 512 * 1024 * 1024
    static let quota: Int64 = 2 * 1024 * 1024 * 1024
    static let maxSnapshot = 2 * 1024 * 1024
    let folder: URL

    static func local() throws -> Library {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var folder = base.appendingPathComponent("MPX Local Player", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        return Library(folder: folder)
    }

    func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".wav") }
    func cover(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".png") }
    var state: URL { folder.appendingPathComponent("session.json") }
    var sourceQueue: URL { folder.appendingPathComponent("source-playlist.json") }
    var queueIndex: URL { folder.appendingPathComponent("saved-queue.json") }
    func queueFile(_ second: Bool) -> URL { folder.appendingPathComponent(second ? "queue-b" : "queue-a") }

    private func read(_ path: URL, limit: Int) throws -> Data? {
        let descriptor = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor == -1 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw LocalError.session }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= limit,
              let data = try source.read(upToCount: limit + 1),
              data.count == info.st_size else { throw LocalError.session }
        return data
    }

    func thumbnail(_ id: UUID) -> CGImage? {
        guard let data = try? read(cover(id), limit: 2 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              validSize(source, maxSide: 384) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func validSize(_ source: CGImageSource, maxSide: Int) -> Bool {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return false }
        return (1...maxSide).contains(width) && (1...maxSide).contains(height)
    }

    func restore() throws -> Snapshot? {
        guard let data = try read(state, limit: Self.maxSnapshot) else { return nil }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        try snapshot.validate()
        return snapshot
    }

    // The session is replaced atomically, so locking session.json would
    // lose exclusion at the first checkpoint. Keep this separate inode in
    // place across application launches. Closing the last writer releases it.
    // flock excludes other writers. This lock serializes operations on
    // the same writer, including ordinary asynchronous checkpoints.
    final class Writer: @unchecked Sendable {
        private let descriptor: Int32
        private let operation = NSLock()
        private var cleanupPending: Bool
        let library: Library

        convenience init(_ library: Library) throws {
            var saved: Snapshot?
            try self.init(library, restoring: &saved)
        }

        init(_ library: Library, restoring saved: inout Snapshot?) throws {
            let path = library.folder.appendingPathComponent("writer.lock")
            let fd = open(path.path, O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalError.session }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid() else {
                close(fd)
                throw LocalError.session
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK
                close(fd)
                throw busy ? LocalError.busy : LocalError.session
            }
            do {
                saved = try library.restore()
                cleanupPending = saved?.removal != nil
            } catch {
                close(fd)
                throw error
            }
            descriptor = fd
            self.library = library
        }

        deinit { close(descriptor) }

        func save(_ snapshot: Snapshot) throws {
            try operation.withLock {
                guard !cleanupPending, snapshot.version == 1 else { throw LocalError.session }
                try write(snapshot)
            }
        }

        private func write(_ snapshot: Snapshot) throws {
            try snapshot.validate()
            let data = try JSONEncoder().encode(snapshot)
            guard data.count <= Library.maxSnapshot else { throw LocalError.session }
            try data.write(to: library.state, options: .atomic)
        }

        // One local slot. Publish the selector last, leaving the prior record
        // in place. This digest checks consistency inside a private library,
        // not authenticity against someone able to replace both files.
        private struct SavedQueue: Codable, Equatable {
            let version: Int
            let second: Bool
            let digest: Data
            let copies: [UUID]
        }

        private func savedQueue(_ folder: Int32) throws -> SavedQueue? {
            guard try identity(folder, library.queueIndex) != nil else { return nil }
            guard let data = try library.read(library.queueIndex, limit: 32_768) else { throw LocalError.file }
            let saved = try JSONDecoder().decode(SavedQueue.self, from: data)
            guard saved.version == 1, saved.digest.count == 32, (1...500).contains(saved.copies.count),
                  Set(saved.copies).count == saved.copies.count else { throw LocalError.session }
            return saved
        }

        // Read each referenced WAV once, even when the queue repeats it.
        // Keep only the digest and file identity after each bounded read.
        private func localCopies(_ ids: [UUID], _ tracks: [Track], _ folder: Int32,
                                 missing: LocalError = .file) throws -> [mpx_local_copy] {
            let numbers = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0.element.id, $0.offset) })
            // Resolve the entire list before hashing any audio. A missing
            // last entry can otherwise cost an almost full library read.
            let indices = try ids.map { id in
                guard let index = numbers[id] else { throw missing }
                return index
            }
            let hex = Array("0123456789abcdef".utf8)
            var pins = [PendingRemoval.Identity]()
            let copies = try zip(ids, indices).map { id, index -> mpx_local_copy in
                let path = library.file(id)
                guard let pin = try identity(folder, path), pin.bytes == tracks[index].bytes
                else { throw LocalError.file }
                let fd = openat(folder, path.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw LocalError.file }
                defer { close(fd) }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_ino == pin.inode, info.st_size == pin.bytes,
                      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
                else { throw LocalError.file }
                let handle = mpx_wave_open(path.path)
                guard handle != 0 else { throw LocalError.format }
                defer { mpx_wave_close(handle) }
                guard try Format(handle: handle) == tracks[index].format else { throw LocalError.format }
                var remaining = pin.bytes
                var hash = SHA256()
                while remaining > 0 {
                    guard let block = try input.read(upToCount: min(Int(remaining), 65_536)),
                          !block.isEmpty else { throw LocalError.file }
                    hash.update(data: block)
                    remaining -= Int64(block.count)
                }
                var end = stat()
                guard fstat(fd, &end) == 0, end.st_size == info.st_size, end.st_nlink == 1,
                      end.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                      end.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
                      try identity(folder, path) == pin else { throw LocalError.file }
                pins.append(pin)
                var copy = mpx_local_copy()
                copy.track = UInt64(index + 1)
                copy.bytes = UInt64(pin.bytes)
                copy.frames = tracks[index].format.frames
                let digest = hash.finalize().flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }
                withUnsafeMutableBytes(of: &copy.uuid) { $0.copyBytes(from: id.uuidString.utf8) }
                withUnsafeMutableBytes(of: &copy.sha256) { $0.copyBytes(from: digest) }
                return copy
            }
            for (id, pin) in zip(ids, pins) {
                guard try identity(folder, library.file(id)) == pin else { throw LocalError.file }
            }
            return copies
        }

        func saveQueue(_ state: Snapshot, queue: UInt64) throws {
            try operation.withLock {
                let folder = try lockedFolder()
                defer { close(folder) }
                guard !cleanupPending, state.version == 1, !state.order.isEmpty, try library.restore() == state,
                      mpx_count(queue) == state.order.count else { throw LocalError.session }
                let selected = mpx_current(queue)
                var frame: UInt64 = 0
                for (index, number) in state.order.enumerated() {
                    guard mpx_track_at(queue, UInt64(index)) == number,
                          (mpx_occurrence(queue, UInt64(index)) == selected) == (index == state.index)
                    else { throw LocalError.session }
                    if index == state.index {
                        let format = state.tracks[Int(number) - 1].format
                        guard state.position < format.seconds else { throw LocalError.session }
                        frame = format.startFrame(at: state.position)
                    }
                }
                let old = try savedQueue(folder)
                let ids = Set(state.order).sorted().map { state.tracks[Int($0) - 1].id }
                let copies = try localCopies(ids, state.tracks, folder)
                var bytes = [UInt8](repeating: 0, count: 70_000)
                let n = mpx_playlist_encode(queue, selected, frame, copies, UInt32(copies.count), &bytes, 70_000)
                guard n > 0, n <= bytes.count else { throw LocalError.session }
                let data = Data(bytes.prefix(Int(n)))
                let saved = SavedQueue(version: 1, second: !(old?.second ?? true),
                                       digest: Data(SHA256.hash(data: data)), copies: ids)
                let target = library.queueFile(saved.second)
                _ = try identity(folder, target)
                try data.write(to: target, options: .atomic)
                guard try library.read(target, limit: 70_000) == data, try savedQueue(folder) == old,
                      try library.restore() == state else { throw LocalError.session }
                do {
                    try JSONEncoder().encode(saved).write(to: library.queueIndex, options: .atomic)
                } catch {
                    let disk: SavedQueue?
                    do { disk = try savedQueue(folder) }
                    catch { throw LocalError.uncertainCommit }
                    if disk == old { throw error }
                    guard disk == saved else { throw LocalError.uncertainCommit }
                }
            }
        }

        // Return a new Rust handle only after the working session commits.
        func restoreQueue(_ before: Snapshot) throws -> (UInt64, Double) {
            try operation.withLock {
                let folder = try lockedFolder()
                defer { close(folder) }
                guard !cleanupPending, before.version == 1 else { throw LocalError.session }
                guard let saved = try savedQueue(folder) else { throw LocalError.noSavedQueue }
                guard try library.restore() == before else { throw LocalError.session }
                let path = library.queueFile(saved.second)
                guard try identity(folder, path) != nil,
                      let data = try library.read(path, limit: 70_000),
                      Data(SHA256.hash(data: data)) == saved.digest else { throw LocalError.session }
                let copies = try localCopies(saved.copies, before.tracks, folder, missing: .missingSavedCopy)
                var frame: UInt64 = 0
                let raw = data.withUnsafeBytes { input in
                    mpx_playlist_restore(input.bindMemory(to: UInt8.self).baseAddress, UInt32(data.count),
                                         true, copies, UInt32(copies.count), &frame)
                }
                return try commitQueue(raw, frame, before) {
                    try savedQueue(folder) == saved && library.read(path, limit: 70_000) == data
                }
            }
        }

        private func commitQueue(_ raw: UInt64, _ frame: UInt64, _ before: Snapshot,
                                 unchanged: () throws -> Bool) throws -> (UInt64, Double) {
            guard raw != 0 else { throw LocalError.session }
            var committed = false
            defer { if !committed { mpx_queue_destroy(raw) } }
            let order = (0..<mpx_count(raw)).map { mpx_track_at(raw, $0) }
            let current = mpx_current(raw)
            let index = order.indices.first { mpx_occurrence(raw, UInt64($0)) == current }
            guard !order.isEmpty, order.allSatisfy({ $0 > 0 && $0 <= before.tracks.count }),
                  index != nil || (current == 0 && frame == 0) else { throw LocalError.session }
            var seconds = 0.0
            if let index {
                let format = before.tracks[Int(order[index]) - 1].format
                seconds = Format.time(frame: frame, rate: format.rate)
                guard format.startFrame(at: seconds) == frame else { throw LocalError.session }
            }
            let next = Snapshot(version: 1, tracks: before.tracks, order: order, index: index, position: seconds)
            guard try unchanged(), try library.restore() == before else { throw LocalError.session }
            do {
                try write(next)
            } catch {
                let disk = try? library.restore()
                if disk == before { throw error }
                guard disk == next else { throw LocalError.uncertainCommit }
            }
            committed = true
            return (raw, seconds)
        }

        // The record and its complete mapping move together. Compare both with
        // independent evidence, never with a digest obtained from this file.
        private struct SourceSave: Codable, Equatable {
            let source: SourcePlaylist
            let record: Data
            static let limit = 224 * 1024
        }

        private func sourceSave(_ folder: Int32) throws -> SourceSave? {
            let path = library.sourceQueue
            guard try identity(folder, path) != nil else { return nil }
            guard let data = try library.read(path, limit: SourceSave.limit) else { throw LocalError.file }
            let saved = try JSONDecoder().decode(SourceSave.self, from: data)
            guard saved.source.matches(saved.record) else { throw LocalError.session }
            return saved
        }

        private func openSource(_ saved: SourceSave, _ before: Snapshot, _ folder: Int32) throws -> (UInt64, UInt64) {
            let source = saved.source
            var selection = mpx_playlist_source()
            selection.server = source.server
            selection.revision = source.revision
            selection.library_len = UInt8(source.library.utf8.count)
            selection.playlist_len = UInt8(source.id.utf8.count)
            withUnsafeMutableBytes(of: &selection.library) { $0.copyBytes(from: source.library.utf8) }
            withUnsafeMutableBytes(of: &selection.playlist) { $0.copyBytes(from: source.id.utf8) }
            let local = try localCopies(source.copies.map(\.uuid), before.tracks, folder)
            let copies = zip(local, source.copies).map { wav, binding in
                var copy = mpx_source_copy()
                copy.local = wav
                copy.id_len = UInt8(binding.id.utf8.count)
                withUnsafeMutableBytes(of: &copy.id) { $0.copyBytes(from: binding.id.utf8) }
                return copy
            }
            var frame: UInt64 = 0
            let raw = saved.record.withUnsafeBytes { bytes in
                mpx_source_playlist_restore(bytes.bindMemory(to: UInt8.self).baseAddress,
                    UInt32(bytes.count), true, &selection, copies, UInt32(copies.count), &frame)
            }
            guard raw != 0 else { throw LocalError.session }
            return (raw, frame)
        }

        func saveSourcePlaylist(_ before: Snapshot, _ source: SourcePlaylist, record: Data,
                                replacing previous: SourcePlaylist?) throws {
            try operation.withLock {
                let folder = try lockedFolder()
                defer { close(folder) }
                guard !cleanupPending, before.version == 1, try library.restore() == before,
                      source.matches(record), previous?.valid != false,
                      try sourceSave(folder)?.source == previous
                else { throw LocalError.session }
                let saved = SourceSave(source: source, record: record)
                let (raw, _) = try openSource(saved, before, folder)
                mpx_queue_destroy(raw)
                let data = try JSONEncoder().encode(saved)
                guard data.count <= SourceSave.limit, try sourceSave(folder)?.source == previous,
                      try library.restore() == before else { throw LocalError.session }
                do {
                    try data.write(to: library.sourceQueue, options: .atomic)
                } catch {
                    let disk: SourceSave?
                    do { disk = try sourceSave(folder) }
                    catch { throw LocalError.uncertainCommit }
                    if disk?.source == previous { throw error }
                    guard disk == saved else { throw LocalError.uncertainCommit }
                }
            }
        }

        func restoreSourcePlaylist(_ before: Snapshot, _ expected: SourcePlaylist) throws -> (UInt64, Double) {
            try operation.withLock {
                let folder = try lockedFolder()
                defer { close(folder) }
                guard !cleanupPending, before.version == 1, try library.restore() == before,
                      expected.valid, let saved = try sourceSave(folder), saved.source == expected
                else { throw LocalError.session }
                let (raw, frame) = try openSource(saved, before, folder)
                return try commitQueue(raw, frame, before) {
                    try sourceSave(folder) == saved
                }
            }
        }

        // Check the proposed queue independently of the live player. Keep
        // the index of this occurrence, even among identical saved copies.
        func stageRemoval(before: Snapshot, after: Snapshot, track: Track) throws -> Snapshot {
            try operation.withLock {
                guard !cleanupPending, before.version == 1, after.version == 1,
                      let index = before.tracks.firstIndex(of: track) else { throw LocalError.session }
                try before.validate()
                try after.validate()
                let number = UInt64(index + 1)
                let kept = before.order.indices.filter { before.order[$0] != number }
                let selected = before.index.flatMap { kept.firstIndex(of: $0) }
                let order = kept.map { before.order[$0] > number ? before.order[$0] - 1 : before.order[$0] }
                guard after.tracks == before.tracks.filter({ $0.id != track.id }), after.order == order,
                      after.index == selected, after.position == (selected == nil ? 0 : before.position)
                else { throw LocalError.session }

                let folder = try lockedFolder()
                defer { close(folder) }
                guard try library.restore() == before,
                      let wav = try identity(folder, library.file(track.id)), wav.bytes == track.bytes
                else { throw LocalError.session }
                let art = try identity(folder, library.cover(track.id))
                let removal = PendingRemoval(id: track.id, wav: wav, art: art)
                let marked = Snapshot(version: 2, tracks: after.tracks, order: order, index: selected,
                                      position: after.position, removal: removal)
                do {
                    try write(marked)
                } catch {
                    // Never resume normal writes on an indeterminate result.
                    let disk = try? library.restore()
                    cleanupPending = disk != before
                    if disk == before { throw error }
                    guard disk == marked else { throw LocalError.uncertainCommit }
                }
                cleanupPending = true
                return marked
            }
        }

        // Retry on startup or after a failed cleanup with the SAME persisted
        // marker. A missing pinned file may have been unlinked before exit.
        func finishRemoval(_ marked: Snapshot) throws -> Snapshot {
            try operation.withLock {
                guard cleanupPending, let removal = marked.removal else { throw LocalError.session }
                try marked.validate()
                let folder = try lockedFolder()
                defer { close(folder) }
                guard try library.restore() == marked else { throw LocalError.session }
                let files = [(library.file(removal.id), Optional(removal.wav)),
                             (library.cover(removal.id), removal.art)]
                // Check both before touching either. Recheck each name at
                // removal. Artwork absent at staging never gains authority.
                for (path, pin) in files {
                    if let actual = try identity(folder, path), actual != pin { throw LocalError.file }
                }
                for (path, pin) in files {
                    guard let actual = try identity(folder, path) else { continue }
                    guard actual == pin, unlinkat(folder, path.lastPathComponent, 0) == 0
                    else { throw LocalError.file }
                }
                guard try library.restore() == marked else { throw LocalError.session }
                let clean = Snapshot(version: 1, tracks: marked.tracks, order: marked.order,
                                     index: marked.index, position: marked.position)
                do {
                    try write(clean)
                } catch {
                    guard (try? library.restore()) == clean else { throw error }
                }
                cleanupPending = false
                return clean
            }
        }

        // Anchor leaf operations to the app directory containing our writer
        // lock. Cooperating processes must hold this lock for all changes.
        private func lockedFolder() throws -> Int32 {
            let fd = open(library.folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw LocalError.file }
            var folder = stat(), held = stat(), named = stat()
            guard fstat(fd, &folder) == 0, folder.st_uid == geteuid(), folder.st_mode & 0o022 == 0,
                  fstat(descriptor, &held) == 0, held.st_nlink == 1,
                  fstatat(fd, "writer.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
                close(fd)
                throw LocalError.file
            }
            return fd
        }

        private func identity(_ folder: Int32, _ path: URL) throws -> PendingRemoval.Identity? {
            var file = stat()
            guard fstatat(folder, path.lastPathComponent, &file, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw LocalError.file
            }
            guard file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1, file.st_uid == geteuid()
            else { throw LocalError.file }
            return PendingRemoval.Identity(inode: file.st_ino, birthSeconds: file.st_birthtimespec.tv_sec,
                birthNanoseconds: file.st_birthtimespec.tv_nsec, modifiedSeconds: file.st_mtimespec.tv_sec,
                modifiedNanoseconds: file.st_mtimespec.tv_nsec, bytes: file.st_size)
        }
    }

    // Only the app-selected local file is read. Publish a unique private copy
    // after bounded reads and a Rust probe. Never retain the source URL.
    func copy(_ source: URL, available: Int64) throws -> Track {
        guard source.isFileURL, !source.path.contains("\0"), source.host().map({ $0.isEmpty || $0 == "localhost" }) ?? true,
              source.pathExtension.lowercased() == "wav" else { throw LocalError.file }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LocalError.file }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw LocalError.file }
        guard info.st_size >= 44, info.st_size <= min(Self.maxBytes, available) else { throw LocalError.size }
        let id = UUID()
        let path = file(id)
        let out = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard out >= 0 else { throw LocalError.file }
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: path) } }
        var count = info.st_size
        while count > 0 {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: Int(min(count, 65536))), !data.isEmpty
                else { throw LocalError.file }
            try output.write(contentsOf: data)
            count -= Int64(data.count)
        }
        try output.close()
        var end = stat()
        guard fstat(fd, &end) == 0, end.st_size == info.st_size,
              end.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              end.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw LocalError.file }
        let handle = mpx_wave_open(path.path)
        guard handle != 0 else { throw LocalError.format }
        defer { mpx_wave_close(handle) }
        let format = try Format(handle: handle)
        let audioBytes = Int64(format.frames) * Int64(format.channels) * Int64(format.bits / 8)
        let tags = info.st_size - audioBytes <= 4_194_304 ? metadata(path, id: id) : [:]
        keep = true
        return Track(id: id, title: tags["title"] ?? cleaned(source.deletingPathExtension().lastPathComponent)
                     ?? "Untitled recording", artist: tags["artist"], album: tags["album"],
                     format: format, bytes: info.st_size)
    }

    private func cleaned(_ text: String) -> String? {
        let value = String(text.unicodeScalars.prefix(120).filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    // AudioToolbox only extracts optional display tags from a validated copy.
    // Downsample artwork once. The original and its metadata stay untouched.
    private func metadata(_ path: URL, id: UUID) -> [String: String] {
        var audio: AudioFileID?
        guard AudioFileOpenURL(path as CFURL, .readPermission, kAudioFileWAVEType, &audio) == noErr,
              let audio else { return [:] }
        defer { AudioFileClose(audio) }
        var size = UInt32(MemoryLayout<CFDictionary?>.size)
        var info: Unmanaged<CFDictionary>?
        var result: [String: String] = [:]
        if AudioFileGetProperty(audio, kAudioFilePropertyInfoDictionary, &size, &info) == noErr,
           let tags = info?.takeRetainedValue() as? [String: Any] {
            for key in ["title", "artist", "album"] {
                if let value = tags[key] as? String { result[key] = cleaned(value) }
            }
        }
        if result["album"] == nil, let album = WaveAlbum.read(audio) {
            result["album"] = cleaned(album)
        }
        var art: Unmanaged<CFData>?
        size = UInt32(MemoryLayout<CFData?>.size)
        let status = AudioFileGetProperty(audio, kAudioFilePropertyAlbumArtwork, &size, &art)
        let native = status == noErr ? art?.takeRetainedValue() : nil
        if let data = native ?? WaveCover.read(audio).map({ $0 as CFData }),
           CFDataGetLength(data) <= 4_194_304,
           let source = CGImageSourceCreateWithData(data, nil), validSize(source, maxSide: 4096),
           let type = CGImageSourceGetType(source) as String?, ["public.jpeg", "public.png"].contains(type),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 384,
            kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
           native != nil || (CGImageSourceGetStatus(source) == .statusComplete &&
                            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete),
           let destination = CGImageDestinationCreateWithURL(cover(id) as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            if !CGImageDestinationFinalize(destination) {
                try? FileManager.default.removeItem(at: cover(id))
            }
        }
        return result
    }
}

// Some WAVE files expose their ID3 tag only as RIFF user data. Ask for one
// complete chunk on import, never a scan of audio samples or a URL.
enum WaveCover {
    static func read(_ audio: AudioFileID) -> Data? {
        var selected: UInt32?
        for id: UInt32 in [0x6964_3320, 0x4944_3320] { // "id3 " or "ID3 "
            var count: UInt32 = 0
            guard AudioFileCountUserData(audio, id, &count) == noErr else { return nil }
            if count == 0 { continue }
            guard count == 1, selected == nil else { return nil }
            selected = id
        }
        var size: UInt32 = 0
        guard let id = selected, AudioFileGetUserDataSize(audio, id, 0, &size) == noErr,
              (10...4_194_304).contains(size) else { return nil }
        var tag = Data(count: Int(size))
        let complete = tag.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            return AudioFileGetUserData(audio, id, 0, &size, base) == noErr
        }
        guard complete, size == tag.count else { return nil }
        let span = tag.withUnsafeBytes { bytes in
            mpx_wave_front_cover(bytes.bindMemory(to: UInt8.self).baseAddress, size)
        }
        let offset = Int(span.offset), length = Int(span.length)
        guard length > 0, offset <= tag.count - length else { return nil }
        let image = tag[offset..<(offset + length)]
        return validPixels(image) ? image : nil
    }

    // The container CRCs can be correct even when the compressed pixels
    // end early. Check the exact zlib stream before handing it to ImageIO.
    private static func validPixels(_ image: Data) -> Bool {
        let base = image.startIndex
        func integer(_ pos: Int) -> Int {
            image[pos..<(pos + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        guard image.count >= 33 else { return false }
        let width = integer(base + 16), height = integer(base + 20)
        guard (1...4096).contains(width), (1...4096).contains(height) else { return false }
        // Rust has already checked noninterlaced RGB8/RGBA8 and chunk order.
        let stride = 1 + width * (image[base + 25] == 2 ? 3 : 4)
        var pos = base + 33
        var payload = Data()
        while pos <= image.endIndex - 12 {
            let count = integer(pos)
            guard count <= image.endIndex - pos - 12 else { return false }
            if integer(pos + 4) == 0x4944_4154 {
                let bytes = image[(pos + 8)..<(pos + 8 + count)]
                if payload.isEmpty { payload = bytes } else { payload.append(bytes) }
            }
            pos += 12 + count
        }
        return payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let data = raw.bindMemory(to: UInt8.self)
            guard data.count > 6, let start = data.baseAddress,
                  data[0] & 15 == 8, data[0] >> 4 <= 7, data[1] & 32 == 0,
                  (Int(data[0]) * 256 + Int(data[1])) % 31 == 0 else { return false }
            let check = data.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
            return buffer.withUnsafeMutableBufferPointer { block in
                guard let outputBase = block.baseAddress else { return false }
                var stream = compression_stream(dst_ptr: outputBase, dst_size: 0, src_ptr: start, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
                    else { return false }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = start + 2
                stream.src_size = data.count - 6
                let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                var low = 1, high = 0, count = 0, nextRow = 0
                while !Task.isCancelled {
                    let before = stream.src_size
                    stream.dst_ptr = outputBase
                    stream.dst_size = block.count
                    let status = compression_stream_process(&stream, flags)
                    let output = block.count - stream.dst_size
                    guard status != COMPRESSION_STATUS_ERROR, output <= height * stride - count else { return false }
                    while nextRow < count + output {
                        guard block[nextRow - count] <= 4 else { return false }
                        nextRow += stride
                    }
                    // Adler-32 sums fit in 64 bits for a 32 KiB block.
                    for byte in block.prefix(output) {
                        low += Int(byte)
                        high += low
                    }
                    low %= 65521
                    high %= 65521
                    count += output
                    if status == COMPRESSION_STATUS_END {
                        return stream.src_size == 0 && count == height * stride && (high << 16 | low) == check
                    }
                    if output == 0 && before == stream.src_size { return false }
                }
                return false
            }
        }
    }
}

// AudioToolbox locates the WAVE chunk after the Rust probe. Only inspect
// one bounded optional LIST payload. Never search PCM for tag-like bytes.
enum WaveAlbum {
    private static let maxBytes = 65_536

    static func read(_ audio: AudioFileID) -> String? {
        let list: UInt32 = 0x4c49_5354 // LIST
        var count: UInt32 = 0
        var size: UInt32 = 0
        guard AudioFileCountUserData(audio, list, &count) == noErr, count == 1,
              AudioFileGetUserDataSize(audio, list, 0, &size) == noErr, (4...maxBytes).contains(Int(size))
            else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(size))
        guard AudioFileGetUserData(audio, list, 0, &size, &bytes) == noErr, size == bytes.count
            else { return nil }
        return parse(bytes)
    }

    static func parse(_ bytes: [UInt8]) -> String? {
        guard bytes.count <= maxBytes, bytes.starts(with: "INFO".utf8) else { return nil }
        var offset = 4
        var album: String?
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { return nil }
            let product = bytes[offset...].starts(with: "IPRD".utf8)
            let size = bytes[(offset + 4)..<(offset + 8)].reversed().reduce(0) { ($0 << 8) | Int($1) }
            offset += 8
            guard size <= bytes.count - offset else { return nil }
            if product {
                // INFO code pages vary. Only accept unambiguous, terminated
                // printable text within the existing display limit.
                let field = bytes[offset..<(offset + size)]
                guard album == nil, (2...121).contains(size), field.last == 0,
                      field.dropLast().allSatisfy({ (32...126).contains($0) }) else { return nil }
                album = String(decoding: field.dropLast(), as: UTF8.self)
            }
            offset += size
            if !size.isMultiple(of: 2) {
                guard offset < bytes.count, bytes[offset] == 0 else { return nil }
                offset += 1
            }
        }
        return album
    }
}
