import CryptoKit
import Observation
import Compression
import CoreGraphics
import Foundation
import ImageIO

/// Off the audio path. No image requests, filenames, raw tags or persistent cache.
/// Container validation follows MPX tools/display.swift. The selected player
/// can display a larger still than the preselection preview budget.
enum ListenerArtwork {
    private static func bounded(_ width: Int, _ height: Int) -> Bool {
        (1...4096).contains(width) && (1...4096).contains(height) && width * height <= 4_194_304
    }

    private static let crcTable: [UInt32] = (0..<256).map { number in
        var c = UInt32(number)
        for _ in 0..<8 { c = (c >> 1) ^ (c & 1 == 0 ? 0 : 0xedb88320) }
        return c
    }

    // ImageIO can report completion and substitute black pixels for a damaged
    // IDAT. Ask the OS inflater to check the bounded scanlines first. Accept
    // non-interlaced standard PNGs only. No reconstructed image is kept here.
    private static func scanlines(_ header: Data, _ compressed: Data, _ width: Int, _ height: Int) -> Bool {
        let depth = Int(header[24])
        let channels: Int
        switch header[25] {
        case 0, 3: channels = 1
        case 2: channels = 3
        case 4: channels = 2
        case 6: channels = 4
        default: return false
        }
        guard [1, 2, 4, 8, 16].contains(depth), channels == 1 || depth >= 8,
              header[25] != 3 || depth <= 8, header[26...28].allSatisfy({ $0 == 0 }),
              compressed.count > 6, compressed[0] & 15 == 8, compressed[0] <= 120,
              compressed[1] & 32 == 0, (Int(compressed[0]) * 256 + Int(compressed[1])) % 31 == 0
        else { return false }
        let stride = 1 + (width * channels * depth + 7) / 8
        var output = [UInt8](repeating: 0, count: 16_384)
        return compressed.withUnsafeBytes { raw in
            output.withUnsafeMutableBufferPointer { buffer in
                guard let source = raw.bindMemory(to: UInt8.self).baseAddress,
                      let dest = buffer.baseAddress else { return false }
                var stream = compression_stream(dst_ptr: dest, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
                        == COMPRESSION_STATUS_OK else { return false }
                defer { compression_stream_destroy(&stream) }
                // The OS reads raw DEFLATE. Check the zlib header above and Adler-32 below.
                stream.src_ptr = source + 2
                // Withhold the last compressed byte. The decoder can otherwise
                // read past the end marker and accept trailing compressed data.
                stream.src_size = raw.count - 7
                var final = false
                var count = 0, a = 1, b = 0
                while true {
                    stream.dst_ptr = dest
                    stream.dst_size = buffer.count
                    let status = compression_stream_process(&stream, final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let n = buffer.count - stream.dst_size
                    guard n <= height * stride - count else { return false }
                    for byte in buffer.prefix(n) {
                        if count % stride == 0 && byte > 4 { return false }
                        a = (a + Int(byte)) % 65521
                        b = (b + a) % 65521
                        count += 1
                    }
                    if status == COMPRESSION_STATUS_END {
                        let checksum = raw.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
                        return final && stream.src_size == 0 && count == height * stride && checksum == (b << 16) | a
                    }
                    guard status == COMPRESSION_STATUS_OK else { return false }
                    if stream.src_size == 0 && !final && n < buffer.count {
                        final = true
                        stream.src_ptr = source + raw.count - 5
                        stream.src_size = 1
                    } else if n == 0 { return false }
                }
            }
        }
    }

    // ImageIO can tolerate damaged or animated input. Check the complete envelope
    // before passing the bytes to the OS, including CRCs on ancillary chunks.
    private static func png(_ bytes: Data) -> (Int, Int)? {
        func word(_ i: Int) -> Int {
            bytes[i..<(i + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        guard bytes.count >= 33, bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              word(8) == 13, word(12) == 0x49484452, bounded(word(16), word(20)) else { return nil }
        var i = 8
        var data = Data()
        var closed = false
        while i <= bytes.count - 12 {
            let end = i + 8 + word(i)
            guard end <= bytes.count - 4 else { return nil }
            var crc = UInt32.max
            for b in bytes[(i + 4)..<end] {
                crc = crcTable[Int(UInt8(truncatingIfNeeded: crc) ^ b)] ^ (crc >> 8)
            }
            guard Int(~crc) == word(end) else { return nil }
            let kind = word(i + 4)
            if !data.isEmpty && kind != 0x49444154 { closed = true }
            switch kind {
            case 0x49484452: guard i == 8 else { return nil } // IHDR
            case 0x6163544c, 0x6663544c, 0x66644154: return nil // acTL, fcTL, fdAT
            // Decline compressed metadata with separate expansion limits.
            case 0x69434350, 0x7a545874, 0x69545874: return nil // iCCP, zTXt, iTXt
            case 0x49444154: // IDAT
                guard !closed else { return nil }
                data.append(bytes[(i + 8)..<end])
            case 0x49454e44: // IEND
                guard word(i) == 0, end + 4 == bytes.count,
                      scanlines(bytes, data, word(16), word(20)) else { return nil }
                return (word(16), word(20))
            default: break
            }
            i = end + 4
        }
        return nil
    }

    // Follow marker lengths, stuffed bytes and restart markers through all scans.
    // Reject a second frame, embedded multi-picture directory or bytes after EOI.
    private static func jpeg(_ bytes: Data) -> (Int, Int)? {
        func word(_ i: Int) -> Int { Int(bytes[i]) << 8 | Int(bytes[i + 1]) }
        guard bytes.starts(with: [0xff, 0xd8]) else { return nil }
        var frame: (Int, Int)?
        var i = 2
        var scan = false
        var hasData = false
        while i < bytes.count {
            if bytes[i] != 0xff {
                guard scan else { return nil }
                hasData = true
                i += 1
                continue
            }
            while i < bytes.count && bytes[i] == 0xff { i += 1 }
            guard i < bytes.count else { return nil }
            let marker = bytes[i]
            i += 1
            if marker == 0 || (0xd0...0xd7).contains(marker) {
                guard scan else { return nil }
                continue
            }
            if marker == 0xd9 { return hasData && i == bytes.count ? frame : nil }
            guard i <= bytes.count - 2 else { return nil }
            let length = word(i)
            guard length >= 2, length <= bytes.count - i else { return nil }
            scan = marker == 0xda
            switch marker {
            case 0xc0...0xc2:
                guard frame == nil, length >= 11, bounded(word(i + 5), word(i + 3)) else { return nil }
                frame = (word(i + 5), word(i + 3))
            case 0xda: guard frame != nil else { return nil }
            case 0xe2:
                if length >= 6 && bytes[(i + 2)..<(i + 6)].elementsEqual([77, 80, 70, 0]) { return nil }
            case 0xc4, 0xdb, 0xdd, 0xe0...0xef, 0xfe: break
            default: return nil
            }
            i += length
        }
        return nil
    }

    static func decode(_ bytes: Data) -> CGImage? {
        guard bytes.startIndex == 0, !bytes.isEmpty, bytes.count <= 2 * 1024 * 1024 else { return nil }
        let isPNG = bytes.first == 137
        let type = isPNG ? "public.png" : "public.jpeg"
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let (w, h) = isPNG ? png(bytes) : jpeg(bytes),
              let source = CGImageSourceCreateWithData(bytes as CFData, options),
              CGImageSourceGetType(source) as String? == type,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == w,
              info[kCGImagePropertyPixelHeight] as? Int == h else { return nil }

        // With an early EOI ImageIO may pad missing JPEG rows. Require the
        // incremental decoder to finish the frame before supplying the marker.
        if !isPNG {
            let partial = CGImageSourceCreateIncremental(nil)
            CGImageSourceUpdateData(partial, bytes.dropLast(2) as CFData, false)
            let immediate = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard CGImageSourceCreateImageAtIndex(partial, 0, immediate) != nil,
                  CGImageSourceGetStatusAtIndex(partial, 0) == .statusComplete else { return nil }
        }

        let resize: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(512, max(w, h))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, resize as CFDictionary),
              (1...512).contains(image.width), (1...512).contains(image.height),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        // A fresh, black-backed bitmap discards hidden colors in transparent pixels.

        let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: space, bitmapInfo: flags) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        return context.makeImage()
    }
}

// Keep one decode in flight even across fast changes of recording.
actor FrontDecoder {
    static let shared = FrontDecoder()

    func decode(_ data: Data) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return ListenerArtwork.decode(data)
    }
}

// The listening channel cannot supply this input. A separate host is
// responsible for authenticating the publication, peer and precise page,
// and for withdrawing the visit synchronously on denial or retirement.
@MainActor @Observable
final class ShelfDisplay {
    struct Credit: Decodable {
        enum Role: String, Decodable, CaseIterable {
            case artist, albumArtist, performer, composer, arranger
        }
        let role: Role
        let label: String
        let position: Int
        let source: String
    }

    struct Cover {
        let image: CGImage
        let external: Bool
    }

    // Slots refer to the ordered, independently approved page. The host
    // supplies a group only after establishing common release provenance.
    struct Album {
        let members: UInt16
        let representative: Int
    }

    // A large edition is an independent decision over the entire release.
    // The trusted host resolves each ordered identity to an immutable row
    // in the same catalog. Only the nominated visible slot supplies pixels.
    struct Edition {
        struct Member {
            let track, version: String
            let page: ListenerPage
            let row: UUID
        }
        let members: [Member]
        let representative: Int
    }

    // The host authenticates this exact field table together with the
    // ordered recording identities, visit, publication and expiry.
    // Never infer this permission from a display row or its JSON.
    struct Fields {
        let catalogNumber, medium: Bool
    }

    // Supply both nullable values only from the additional bounded
    // callback for this slot. An omitted callback is not an empty reply.
    struct Originals {
        let visit, row: UUID
        let track, version: String
        let catalogNumber, medium: String?
    }

    struct Entry {
        let catalogNumber, medium: String?
        let image: CGImage?
        var cover: Cover? { image.map { Cover(image: $0, external: external) } }
        let revision: String?
        let external: Bool
        let credits: [Credit]
        let title, album, discNumber, trackNumber: String?
        let edition, releaseVersion, date, originalDate, year: String?

        fileprivate(set) var native: [NativeTag] = []

        var release: [String] {
            [edition, releaseVersion, date, year == date ? nil : year, originalDate].compactMap { $0 }
        }

        // The listener's edited display text and the original tags are
        // distinct. Suppress only an exact repeat of an existing label.
        func originals(for row: GalleryTrack) -> [String] {
            var fields = [String]()
            if let title, !title.utf8.elementsEqual(row.title.utf8) { fields.append("Title · " + title) }
            if let album, !album.utf8.elementsEqual(row.album.utf8) { fields.append("Album · " + album) }
            if let discNumber { fields.append("Disc " + discNumber) }
            if let trackNumber { fields.append("Track " + trackNumber) }
            if let catalogNumber { fields.append("Catalog · " + catalogNumber) }
            if let medium { fields.append("Medium · " + medium) }
            return fields
        }
    }

    private struct Document: Decodable {
        struct Picture: Decodable {
            let width, height, bytes: Int
            let format, origin, revision: String
        }
        let schema: Int
        let source, track, version: String
        let title, album, discNumber, trackNumber: String?
        let edition, releaseVersion, date, originalDate, year: String?
        let credits: [Credit]
        let art: Picture?
    }

    private struct Visit {
        let id = UUID()
        let source: UUID
        let pages: Set<UUID>
        let deadline: ContinuousClock.Instant
        let rows: [UUID: ListenerRow.PlaylistKey]
        let albums: [Set<UUID>: UUID]
        let permissions: [UUID: Fields]
    }

    fileprivate var valid: Bool {
        guard let visit else { return false }
        return ContinuousClock.now < visit.deadline
    }

    private var visit: Visit?
    private var entries: [UUID: Entry] = [:]
    @ObservationIgnored private var timer: Task<Void, Never>?

    // Only called by a host with an independent decision. Never infer a
    // display approval from the current connection or the playing track.
    func begin(source: UUID, page: ListenerPage, approved: [UUID], albums: [Album] = [],
               editions: [Edition] = [], permissions: [UUID: Fields] = [:],
               until deadline: ContinuousClock.Instant) -> UUID? {
        beginApproved(source: source, page: page, approved: approved, albums: albums,
                      editions: editions, permissions: permissions, nativeRoster: false, until: deadline)
    }

    fileprivate func beginApproved(source: UUID, page: ListenerPage, approved: [UUID], albums: [Album],
                                   editions: [Edition], permissions: [UUID: Fields], nativeRoster: Bool,
                                   until deadline: ContinuousClock.Instant) -> UUID? {
        withdraw()
        let now = ContinuousClock.now
        guard now < deadline, deadline <= now + .seconds(300),
              page.playlistScope != nil, !approved.isEmpty, approved.count <= 16 else { return nil }
        var rows = [UUID: ListenerRow.PlaylistKey]()
        for id in approved {
            guard rows[id] == nil, let row = page.rows.first(where: { $0.id == id }) else { return nil }
            rows[id] = row.playlistKey
        }
        guard permissions.count <= approved.count, permissions.allSatisfy({ row, grant in
            rows[row] != nil && (grant.medium || grant.catalogNumber)
        }) else { return nil }
        guard albums.count <= approved.count, editions.count <= approved.count - albums.count else { return nil }
        var covered: UInt16 = 0
        var groups = [Set<UUID>: UUID]()
        let valid = UInt16.max >> (16 - approved.count)
        for album in albums {
            let bits = album.members
            guard bits != 0, bits & covered == 0, bits & valid == bits,
                  approved.indices.contains(album.representative),
                  bits & (UInt16(1) << album.representative) != 0 else { return nil }
            let ids = approved.indices.filter { bits & (UInt16(1) << $0) != 0 }.map { approved[$0] }
            groups[Set(ids)] = approved[album.representative]
            covered |= bits
        }
        var pages: Set<UUID> = [page.id]
        var used = Set(groups.keys.joined())
        for edition in editions {
            guard ((nativeRoster ? 2 : 17)...4096).contains(edition.members.count),
                  approved.indices.contains(edition.representative) else { return nil }
            let representative = approved[edition.representative]
            var ids = Set<UUID>()
            var recordings = Set<String>()
            for member in edition.members {
                guard member.page.playlistScope == page.playlistScope,
                      member.track.utf8.count == 32, member.version.utf8.count == 64,
                      let row = member.page.rows.first(where: { $0.id == member.row }),
                      row.playlistKey.matches(track: member.track, version: member.version),
                      recordings.insert(member.track + member.version).inserted,
                      used.insert(member.row).inserted else { return nil }
                ids.insert(member.row)
                pages.insert(member.page.id)
            }
            guard ids.contains(representative) else { return nil }
            groups[ids] = representative
        }
        guard ContinuousClock.now < deadline else { return nil }
        let current = Visit(source: source, pages: pages, deadline: deadline, rows: rows,
                            albums: groups, permissions: permissions)
        visit = current
        let id = current.id
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if self?.visit?.id == id { self?.withdraw() }
        }
        return id
    }

    func withdraw() {
        timer?.cancel()
        timer = nil
        visit = nil
        entries.removeAll()
    }

    func update(source: UUID, pages: [ListenerPage]) {
        if let visit, visit.source != source || !visit.pages.isSubset(of: pages.lazy.map(\.id)) {
            withdraw()
        }
    }

    // The Rust worker has already checked the canonical document, slot,
    // picture and visit. Copy just the bounded, admitted presentation.
    // A missing callback clears even a previously visible warm response.
    @discardableResult
    func present(_ id: UUID, row: UUID, originals: Originals? = nil,
                 picturesOnly: Bool = false, admitted: () -> (Data, Data)?) -> Bool {
        presentApproved(id, row: row, originals: originals, picturesOnly: picturesOnly,
                        native: [], admitted: admitted)
    }

    fileprivate func presentApproved(_ id: UUID, row: UUID, originals: Originals?,
                                     picturesOnly: Bool, native: [NativeTag],
                                     admitted: () -> (Data, Data)?) -> Bool {
        // A delayed result from another visit cannot clear its successor.
        // A row outside this visit's approval invalidates the current page.
        guard let current = visit, id == current.id else { return false }
        guard let key = current.rows[row], ContinuousClock.now < current.deadline,
              Self.permitted(originals, for: row, key: key, in: current),
              let (bytes, pixels) = admitted(),
              var entry = Self.entry(key, document: bytes, pixels: pixels, originals: originals, picturesOnly: picturesOnly),
              visit?.id == id, ContinuousClock.now < current.deadline else {
            if visit?.id == id { withdraw() }
            return false
        }
        entry.native = native
        entries[row] = entry
        return true
    }

    func entry(for row: GalleryTrack, source: UUID) -> Entry? {
        guard let visit, visit.source == source, ContinuousClock.now < visit.deadline,
              visit.rows[row.id] == row.key else { return nil }
        return entries[row.id]
    }

    // A group can borrow only pixels. A track, playlist occurrence or
    // recording credit always uses the entry for its own exact copy.
    func albumCover(for tracks: [GalleryTrack], source: UUID) -> Cover? {
        guard let visit, source == visit.source, ContinuousClock.now < visit.deadline,
              (2...4096).contains(tracks.count), !visit.albums.isEmpty else { return nil }
        let ids = Set(tracks.map(\.id))
        guard ids.count == tracks.count, let id = visit.albums[ids],
              let selected = entries[id], let cover = selected.cover else { return nil }
        for track in tracks {
            // Members beyond this page have no recording-level permission.
            if visit.rows[track.id] == nil { continue }
            guard let member = entry(for: track, source: source) else { return nil }
            if let image = member.image {
                guard member.revision == selected.revision, image.width == cover.image.width,
                      image.height == cover.image.height else { return nil }
            }
        }
        return cover
    }

    // Equal labels can put several releases in one tile. Present their
    // covers separately only when complete nominations partition the
    // visible rows. Never combine pages or turn a subset into an album.
    func editionCovers(for tracks: [GalleryTrack], source: UUID) -> [Cover] {
        if let one = albumCover(for: tracks, source: source) { return [one] }
        guard let visit, visit.source == source, ContinuousClock.now < visit.deadline,
              (2...16).contains(tracks.count), visit.albums.count > 1,
              tracks.allSatisfy({ visit.rows[$0.id] == $0.key }) else { return [] }
        var remaining = Set(tracks.map(\.id))
        guard remaining.count == tracks.count else { return [] }
        var result = [Cover]()
        for row in tracks where remaining.contains(row.id) {
            guard let (members, nominee) = visit.albums.first(where: { $0.key.contains(row.id) }),
                  members.isSubset(of: remaining) else { return [] }
            let part = tracks.filter { members.contains($0.id) }
            let cover = members.count == 1 && nominee == row.id
                ? entry(for: row, source: source)?.cover
                : albumCover(for: part, source: source)
            guard let cover else { return [] }
            remaining.subtract(members)
            result.append(cover)
        }
        guard remaining.isEmpty, result.count > 1, ContinuousClock.now < visit.deadline else { return [] }
        return result
    }

    private static func permitted(_ extra: Originals?, for row: UUID,
                                  key: ListenerRow.PlaylistKey, in visit: Visit) -> Bool {
        guard let fields = visit.permissions[row] else { return extra == nil }
        guard let extra, extra.visit == visit.id, extra.row == row,
              extra.track.utf8.prefix(33).count == 32,
              extra.version.utf8.prefix(65).count == 64,
              key.matches(track: extra.track, version: extra.version) else { return false }
        return (fields.catalogNumber || extra.catalogNumber == nil) &&
            (fields.medium || extra.medium == nil)
    }

    private static func entry(_ key: ListenerRow.PlaylistKey, document: Data, pixels: Data,
                              originals: Originals?, picturesOnly: Bool) -> Entry? {
        guard document.count <= 32 * 1024, pixels.count <= 128 * 128 * 3,
              let doc = try? JSONDecoder().decode(Document.self, from: document),
              doc.schema == 1, doc.source == "embedded", key.matches(track: doc.track, version: doc.version),
              doc.credits.count <= 32 else { return nil }
        var last = 0
        var position = 0
        for credit in doc.credits {
            guard let role = Credit.Role.allCases.firstIndex(of: credit.role),
                  role >= last, credit.source == "embedded" else { return nil }
            position = role == last ? position + 1 : 1
            guard credit.position == position else { return nil }
            last = role
        }
        let tags = [originals?.catalogNumber, originals?.medium, doc.title, doc.album, doc.discNumber, doc.trackNumber, doc.edition,
                    doc.releaseVersion, doc.date, doc.year, doc.originalDate].compactMap { $0 }
        if picturesOnly && (!tags.isEmpty || !doc.credits.isEmpty || originals != nil) { return nil }
        guard (tags + doc.credits.map(\.label)).allSatisfy({ text in
            text.utf8.prefix(481).count <= 480 &&
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                text.unicodeScalars.count <= 120 && text.unicodeScalars.allSatisfy {
                    !$0.properties.isBidiControl && $0.properties.generalCategory != .control
                }
        }) else { return nil }
        var image: CGImage?
        if let art = doc.art {
            guard art.format == "rgb8-srgb", ["external", "embedded"].contains(art.origin),
                  (1...128).contains(art.width), (1...128).contains(art.height),
                  pixels.count == art.width * art.height * 3, art.bytes == pixels.count,
                  SHA256.hash(data: pixels).map({ String(format: "%02x", $0) }).joined() == art.revision,
                  let provider = CGDataProvider(data: pixels as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let decoded = CGImage(width: art.width, height: art.height, bitsPerComponent: 8,
                                        bitsPerPixel: 24, bytesPerRow: art.width * 3, space: space,
                                        bitmapInfo: [], provider: provider, decode: nil,
                                        shouldInterpolate: true, intent: .defaultIntent) else { return nil }
            image = decoded
        } else if !pixels.isEmpty { return nil }
        return Entry(catalogNumber: originals?.catalogNumber, medium: originals?.medium,
                     image: image, revision: doc.art?.revision, external: doc.art?.origin == "external", credits: doc.credits,
                     title: doc.title, album: doc.album, discNumber: doc.discNumber, trackNumber: doc.trackNumber,
                     edition: doc.edition, releaseVersion: doc.releaseVersion, date: doc.date,
                     originalDate: doc.originalDate, year: doc.year)
    }
}

// Read only after independent approval of the precise native keys, in order.
// No fallback to ordinary display if the separate labels visit fails.
struct NativeTag {
    let key: String
    let values: [String]
    static let keys = ["title", "album", "artist", "albumartist", "album_artist", "album artist",
                       "performer", "composer", "arranger", "edition", "version", "date", "originaldate",
                       "originalyear", "year", "discnumber", "disc", "tracknumber", "track", "catalognumber",
                       "catalog_number", "catalog number", "media"]

    static func read(_ input: Data, approved: [String]) -> [NativeTag]? {
        guard (1...32911).contains(input.count), approved.count <= 23,
              input.first == UInt8(approved.count), approved.allSatisfy({ $0.utf8.prefix(33).count <= 32 }),
              Set(approved).count == approved.count else { return nil }
        var cursor = input.startIndex + 1
        var credits = 0, total = 0
        var result = [NativeTag]()
        for key in approved {
            guard let index = keys.firstIndex(of: key), input.endIndex - cursor >= 2,
                  input[cursor] == UInt8(index + 1) else { return nil }
            let count = Int(input[cursor+1])
            cursor += 2
            if (2...8).contains(index) {
                credits += count
                guard credits <= 32 else { return nil }
            } else if count > 1 { return nil }
            let limit = index < 2 ? 512 : 120
            var values = [String]()
            for _ in 0..<count {
                guard input.endIndex - cursor >= 2 else { return nil }
                let n = 256 * Int(input[cursor]) + Int(input[cursor+1])
                cursor += 2
                total += n
                guard n > 0, n <= limit * 4, total <= 32768, n <= input.endIndex - cursor,
                      let value = String(bytes: input[cursor..<cursor+n], encoding: .utf8),
                      value.utf8.elementsEqual(input[cursor..<cursor+n]),
                      value.unicodeScalars.count <= limit,
                      value.unicodeScalars.contains(where: { !$0.properties.isWhitespace && $0.value != 0x200b }),
                      value.unicodeScalars.allSatisfy({
                          !$0.properties.isBidiControl && $0.properties.generalCategory != .control
                      }) else { return nil }
                values.append(value)
                cursor += n
            }
            result.append(NativeTag(key: key, values: values))
        }
        return cursor == input.endIndex ? result : nil
    }
}

// A display host first obtains a local handle for the visible page, then
// authenticates its own attachment and decision. A handle carries no rights.
// Never ask the listening connection for a decision, tags, pictures or bytes.
@MainActor @Observable
final class ShelfAttachment {
    struct Request: Equatable {
        fileprivate let id = UUID()
        fileprivate let source, page: UUID
        fileprivate let rows: [UUID]
    }

    struct Approval {
        let track, version: String
        let picturesOnly: Bool
        let fields: ShelfDisplay.Fields?
    }

    // Copied synchronously from the independently verified worker. The
    // nullable reply inside an approved field callback differs from no call.
    struct Handoff {
        struct Extra {
            let track, version: String
            let catalogNumber, medium: String?
        }
        let request: Request
        let slot: Int
        let document, pixels: Data
        let extra: Extra?
    }

    private var pending: Request?
    private var committed: Request?
    private var published: ShelfDisplay?
    var display: ShelfDisplay? {
        guard let published, published.valid else { return nil }
        return published
    }

    // Changing the page of interest retires its prior decision immediately.
    // The host must cancel its transport as well as retiring the local handle.
    func prepare(source: UUID, page: ListenerPage, rows: [UUID]) -> Request? {
        clear()
        guard page.playlistScope != nil, (1...16).contains(rows.count),
              Set(rows).count == rows.count, Set(rows).isSubset(of: page.rows.map(\.id)) else { return nil }
        let request = Request(source: source, page: page.id, rows: rows)
        pending = request
        return request
    }

    func retire(_ request: Request) {
        if request == pending || request == committed { clear() }
    }

    func clear() {
        pending = nil
        committed = nil
        published?.withdraw()
        published = nil
    }

    func update(source: UUID, pages: [ListenerPage]) {
        guard let current = pending ?? committed else { return }
        guard current.source == source, pages.contains(where: { $0.id == current.page }) else {
            clear()
            return
        }
        published?.update(source: source, pages: pages)
    }

    // The host authenticates this whole plan for the exact pending request,
    // including every digest and field in order. A listening approval or an
    // ordinary picture handoff cannot be converted to a native label plan.
    struct LabelDecision {
        struct Row {
            let track, version: String
            let fields: [String]
            let documentHash, pixelHash, labelHash: Data
        }
        let request: Request
        let challenge: Data
        let rows: [Row]
    }

    // One independently authenticated decision. Each member must already
    // resolve to an immutable row of this visit. Verification-only members
    // do not acquire any permission to display their own labels or art.
    struct LabelAlbumDecision {
        let labels: LabelDecision
        let release: String
        let source: String
        let origin: String
        let edition: ShelfDisplay.Edition
    }

    func commitLabelAlbum(_ decision: LabelAlbumDecision, player: ListenerPlayer, packets: [Data],
                          until deadline: ContinuousClock.Instant, current: () -> Bool) -> Bool {
        commitNative(decision.labels, album: decision, player: player, packets: packets,
                     until: deadline, current: current)
    }

    private struct AlbumPicture: Decodable {
        struct Front: Decodable, Equatable {
            let source, origin, revision: String
            let width, height: Int
        }
        let art: Front
    }

    // An independent decision for one complete page. The trusted host must
    // retire the request on loss of authority, including after this returns.
    func commitLabels(_ decision: LabelDecision, player: ListenerPlayer, packets: [Data],
                      until deadline: ContinuousClock.Instant, current: () -> Bool) -> Bool {
        commitNative(decision, album: nil, player: player, packets: packets,
                     until: deadline, current: current)
    }

    private func commitNative(_ decision: LabelDecision, album: LabelAlbumDecision?,
                              player: ListenerPlayer, packets: [Data],
                              until deadline: ContinuousClock.Instant, current: () -> Bool) -> Bool {
        let request = decision.request
        guard pending == request else { return false }
        var accepted = false
        defer { if !accepted { retire(request) } }
        guard decision.rows.count == request.rows.count, packets.count == request.rows.count,
              decision.challenge.count == 32, decision.challenge.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }), deadline > .now, deadline <= .now + .seconds(300), current(),
              pending == request else { return false }
        var memberCount = 0
        var nominee: Int?
        var front: AlbumPicture.Front?
        if let album {
            func hex(_ text: String, _ n: Int) -> Bool {
                text.utf8.prefix(n + 1).count == n &&
                    text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            let rows = album.edition.members
            guard hex(album.release, 32), hex(album.source, 64),
                  album.origin == "embedded" || album.origin == "external",
                  (2...4096).contains(rows.count),
                  request.rows.indices.contains(album.edition.representative) else { return false }
            var copies = Set<String>()
            var visible = Set(request.rows)
            for member in rows {
                guard hex(member.track, 32), hex(member.version, 64),
                      copies.insert(member.track).inserted else { return false }
                visible.remove(member.row)
            }
            guard visible.isEmpty else { return false }
            memberCount = rows.count
            nominee = album.edition.representative
        }
        var approved = [Approval]()
        var handoffs = [Handoff]()
        var native = [[NativeTag]]()
        var seen = Set<String>()
        for (index, rule) in decision.rows.enumerated() {
            let kind: UInt8 = album == nil ? 1 : (index == nominee ? 4 : 3)
            let packet = packets[index]
            guard rule.track.utf8.prefix(33).count == 32, rule.version.utf8.prefix(65).count == 64,
                  seen.insert(rule.track).inserted,
                  (48...114879).contains(packet.count), packet.prefix(10).elementsEqual(
                    [77, 80, 88, 68, 2, kind, UInt8(index), UInt8(packets.count),
                     UInt8(memberCount / 256), UInt8(memberCount % 256)]),
                  packet.dropFirst(16).prefix(32).elementsEqual(decision.challenge) else { return false }
            // Data may be a slice with a nonzero start index.
            func word(_ i: Int) -> Int {
                Int(packet[packet.startIndex + i]) * 256 + Int(packet[packet.startIndex + i + 1])
            }
            let d = word(10), p = word(12), l = word(14)
            guard (1...32768).contains(d), (1...49152).contains(p), p.isMultiple(of: 3),
                  (1...32911).contains(l), 48 + d + p + l == packet.count else { return false }
            let doc = Data(packet.dropFirst(48).prefix(d))
            let rgb = Data(packet.dropFirst(48 + d).prefix(p))
            let labels = Data(packet.suffix(l))
            guard rule.documentHash.count == 32, rule.pixelHash.count == 32, rule.labelHash.count == 32,
                  SHA256.hash(data: doc).elementsEqual(rule.documentHash),
                  SHA256.hash(data: rgb).elementsEqual(rule.pixelHash),
                  SHA256.hash(data: labels).elementsEqual(rule.labelHash),
                  let tags = NativeTag.read(labels, approved: rule.fields) else { return false }
            if let album {
                guard let picture = try? JSONDecoder().decode(AlbumPicture.self, from: doc).art,
                      picture.source == album.source, picture.origin == album.origin,
                      front == nil || front == picture else { return false }
                front = picture
            }
            approved.append(Approval(track: rule.track, version: rule.version, picturesOnly: true, fields: nil))
            handoffs.append(Handoff(request: request, slot: index, document: doc, pixels: rgb, extra: nil))
            native.append(tags)
        }
        accepted = publish(request, player: player, approved: approved, handoffs: handoffs,
                           albums: [], editions: album.map { [$0.edition] } ?? [], native: native,
                           until: deadline, current: current)
        return accepted
    }

    // Call once with the complete ordered decision and the entire admitted
    // page. Authenticate the peer, publication, generation, challenge, expiry
    // and record bindings outside the view. Recheck that same decision before
    // making any entry visible. Never assemble a page from separate visits.
    func commit(_ request: Request, player: ListenerPlayer, approved: [Approval],
                handoffs: [Handoff], albums: [ShelfDisplay.Album] = [],
                editions: [ShelfDisplay.Edition] = [], until deadline: ContinuousClock.Instant,
                current: () -> Bool) -> Bool {
        guard pending == request else { return false }
        return publish(request, player: player, approved: approved, handoffs: handoffs,
                       albums: albums, editions: editions, native: nil, until: deadline, current: current)
    }

    private func publish(_ request: Request, player: ListenerPlayer, approved: [Approval],
                         handoffs: [Handoff], albums: [ShelfDisplay.Album],
                         editions: [ShelfDisplay.Edition], native: [[NativeTag]]?,
                         until deadline: ContinuousClock.Instant, current: () -> Bool) -> Bool {
        guard pending == request else { return false }
        let candidate = ShelfDisplay()
        var accepted = false
        defer {
            if !accepted {
                candidate.withdraw()
                retire(request)
            }
        }
        guard player.previews === self, player.displaySource == request.source,
              let page = player.pages.first(where: { $0.id == request.page }),
              approved.count == request.rows.count, handoffs.count == approved.count,
              deadline > .now, deadline <= .now + .seconds(300), current(),
              pending == request else { return false }
        let keys = Dictionary(uniqueKeysWithValues: page.rows.map { ($0.id, $0.playlistKey) })
        var permissions = [UUID: ShelfDisplay.Fields]()
        for (index, row) in request.rows.enumerated() {
            let approval = approved[index]
            guard keys[row]?.matches(track: approval.track, version: approval.version) == true,
                  !approval.picturesOnly || approval.fields == nil else { return false }
            permissions[row] = approval.fields
        }
        guard let id = candidate.beginApproved(source: request.source, page: page, approved: request.rows,
                                       albums: albums, editions: editions, permissions: permissions,
                                       nativeRoster: native != nil, until: deadline) else { return false }
        for (index, row) in request.rows.enumerated() {
            let value = handoffs[index]
            let originals = value.extra.map {
                ShelfDisplay.Originals(visit: id, row: row, track: $0.track, version: $0.version,
                                       catalogNumber: $0.catalogNumber, medium: $0.medium)
            }
            guard value.request == request, value.slot == index,
                  candidate.presentApproved(id, row: row, originals: originals,
                                            picturesOnly: approved[index].picturesOnly,
                                            native: native?[index] ?? [],
                                            admitted: { (value.document, value.pixels) }) else { return false }
        }
        guard current(), pending == request, player.displaySource == request.source else { return false }
        candidate.update(source: request.source, pages: player.pages)
        guard candidate.valid else { return false }
        pending = nil
        committed = request
        published = candidate
        accepted = true
        return true
    }
}
