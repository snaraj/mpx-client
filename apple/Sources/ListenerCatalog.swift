import Foundation

enum ListenerCatalogError: Error, Equatable {
    case invalidReply, stale, unsupported, invalidQuery, busy, retired, changed
}

/// Identity in a list is local to one result page. A copy ID alone can
/// repeat across grants, across libraries and after a rescan.
struct ListenerRow: Identifiable, Sendable {
    let id = UUID()
    fileprivate let page: UUID
    fileprivate let item: CatalogItem
    var title: String { display(item.title, fallback: "Untitled recording") }
    var artist: String { display(item.artist) }
    var album: String { display(item.album) }
    var mime: String { item.mime }
    var playable: Bool { item.playable }
    // For resolving a visit playlist after a verified page refresh. These
    // fields never substitute for the current row UUID when selecting music.
    struct PlaylistKey: Hashable {
        fileprivate let track, version: String
        fileprivate let order: UInt64

        func belongs(to roster: [String: String]) -> Bool {
            roster[track] == version
        }

        func matches(track: String, version: String) -> Bool {
            self.track == track && self.version == version
        }
    }
    var playlistKey: PlaylistKey {
        PlaylistKey(track: item.track, version: item.version, order: item.sequence)
    }
    var displayOrder: UInt64 { item.sequence }

    func matches(_ format: Format) -> Bool {
        playable && item.rate == UInt64(format.rate) && item.channels == UInt64(format.channels) &&
            item.bits == UInt64(format.bits)
    }

    // Keep original labels for the detail comparison. Edits can clear a
    // title, and one multiline label must not hide the rest of a page.
    private func display(_ text: String, fallback: String = "") -> String {
        let short = String(text.unicodeScalars.prefix(1024).filter {
            !$0.properties.isBidiControl && $0.properties.generalCategory != .control
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return short.isEmpty ? fallback : short
    }
}

// This is a snapshot of an existing limit. A channel which does not
// report its allowance keeps the original 66-batch window. It still
// enforces expiry and counts every actual exchange itself.
protocol ListenerSearchAllowance: Sendable {
    var remainingSearchRequests: Int { get }
}

enum ListenerSearchWindow {
    static let history = 66
    static let replyLimit = 1_048_576
    private static let bytes = history * replyLimit
    // Charge a minimum for page, row, navigation and index storage, even
    // for extremely short labels. A new reply can still be a full MiB.
    static let minimumCharge = 2048 * ListenerCatalog.pageSize
    static let maximumPages = bytes / minimumCharge
    // Leave room for 300 s of stereo PCM24 at 192 kHz in 32 KiB requests,
    // plus detail, a header, an overlap and a return to the selected page.
    static let reserved = (300 * 192_000 * 6 + 32_767) / 32_768 + 4

    static func permits(_ pages: [ListenerPage], remaining: Int?, restart: Bool) -> Bool {
        guard let tail = pages.last, restart || (tail.hasNext && tail.number == pages.count) else { return false }
        if let remaining {
            // One new exchange plus a complete walk back to any old hit.
            let walk = restart ? 0 : pages.count
            guard remaining > reserved + walk else { return false }
        } else if !restart && pages.count >= history { return false }
        return restart || pages.reduce(0) { $0 + $1.charge } <= bytes - replyLimit
    }
}

/// An immutable display batch. Only the current page can authorize a
/// selection. An older batch must be fetched and checked again.
struct ListenerPage: Sendable {
    fileprivate let visit: UUID
    let id: UUID
    let rows: [ListenerRow]
    let query: String
    // Only the exact same-visit, revalidated predecessor. For display
    // continuity only. Playback requires the new page and row IDs.
    let rechecked: UUID?
    fileprivate let charge: Int
    let number: Int
    let restarted: Bool
    var hasPrevious: Bool { !history.isEmpty }
    var hasNext: Bool { next != nil }
    var sourceTagsOnly: Bool { revision?.sourceOnly == true }
    fileprivate let after: UInt64
    fileprivate let next: UInt64?
    fileprivate let firstEnd: UInt64?
    fileprivate let history: [UInt64]
    fileprivate let revision: Revision?

    struct PlaylistScope: Equatable {
        fileprivate let visit: UUID
        fileprivate let revision: Revision
    }
    var playlistScope: PlaylistScope? {
        revision.map { PlaylistScope(visit: visit, revision: $0) }
    }

    fileprivate struct Revision: Equatable, Sendable {
        let catalog: String
        let display: String?
        let sourceOnly: Bool
    }
}

enum ListenerPageRequest: Sendable {
    case search(String), next(ListenerPage), previous(ListenerPage), first(ListenerPage)

    var origin: ListenerPage? {
        switch self {
        case .search: nil
        case .next(let page), .previous(let page), .first(let page): page
        }
    }
}

/// Use on a blocking worker. Each instance owns exactly one already
/// authenticated observer channel until a recording takes it over.
final class ListenerCatalog: Sendable {
    private let channel: any ListenerChannel
    private let server: UInt64
    private let library: String
    private let session: UInt8
    private let visit = UUID()
    private let gate = Gate()
    static let pageSize = 32
    private static let replyLimit = ListenerSearchWindow.replyLimit

    init(channel: any ListenerChannel) throws {
        self.channel = channel
        server = channel.server
        library = channel.library
        session = channel.session
        do {
            var probe = ListenerProbe(library: library, session: session, profile: channel.profile)
            while let request = probe.request {
                try checkBinding()
                probe.receive(try channel.exchange(request, limit: ListenerProbe.maxReplyBytes))
            }
            try checkBinding()
            guard probe.state == .complete else { throw ListenerCatalogError.invalidReply }
        } catch {
            channel.cancel()
            throw error
        }
    }

    private func checkBinding() throws {
        guard server != 0, channel.active, channel.server == server, channel.session == session,
              channel.library.utf8.elementsEqual(library.utf8) else { throw ListenerCatalogError.retired }
    }

    static func accepts(_ query: String) -> Bool {
        query.unicodeScalars.prefix(257).count <= 256 &&
            !query.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    }

    func search(_ query: String) throws -> [ListenerRow] {
        try load(.search(query)).rows
    }

    func load(_ action: ListenerPageRequest) throws -> ListenerPage {
        var history: [UInt64] = []
        let query: String
        var after: UInt64 = 0
        var number = 1
        var expectedEnd: UInt64?
        switch action {
        case .search(let text):
            guard Self.accepts(text) else { throw ListenerCatalogError.invalidQuery }
            query = text
        case .next(let page):
            guard let cursor = page.next else { throw ListenerCatalogError.stale }
            query = page.query
            after = cursor
            number = page.number + 1
            history = Array(page.history.suffix(63))
            history.append(page.after)
        case .previous(let page):
            guard let cursor = page.history.last else { throw ListenerCatalogError.stale }
            query = page.query
            after = cursor
            number = page.number - 1
            expectedEnd = page.after
            history = Array(page.history.dropLast())
        case .first(let page):
            guard page.number > 1 else { throw ListenerCatalogError.stale }
            expectedEnd = page.firstEnd
            query = page.query
        }

        let origin = action.origin
        try gate.begin(selection: origin?.id)
        do {
            var restarted = origin?.restarted ?? false
            var result = try fetch(query, after: after)
            // An empty continuation cannot establish continuity. Retry a
            // changed view once, never a denial or a malformed response.
            if let origin, result.revision != origin.revision {
                guard channel.profile == .observer, !restarted else { throw ListenerCatalogError.changed }
                restarted = true
                number = 1
                after = 0
                history = []
                let changed = result.revision
                result = try fetch(query, after: 0)
                if let changed, result.revision != changed { throw ListenerCatalogError.changed }
            } else if let expectedEnd, result.next != expectedEnd {
                throw ListenerCatalogError.invalidReply
            }
            try checkBinding()
            try gate.finish(page: result.id, pinned: channel.profile == .listening ? result.revision?.catalog : nil)
            return ListenerPage(visit: visit, id: result.id, rows: result.rows, query: query,
                                rechecked: nil, charge: result.charge, number: number,
                                restarted: restarted, after: after, next: result.next,
                                firstEnd: number == 1 ? result.next : origin?.firstEnd,
                                history: history, revision: result.revision)
        } catch {
            retire()
            throw error
        }
    }

    private typealias Batch = (id: UUID, rows: [ListenerRow], next: UInt64?,
                               revision: ListenerPage.Revision?, charge: Int)

    private func fetch(_ query: String, after: UInt64) throws -> Batch {
        var fields: CatalogFields = ["op": "search", "protocol": 1, "query": query, "limit": Self.pageSize]
        if after != 0 { fields["after"] = after }
        let (reply, bytes) = try request(fields)
        guard let items = reply["items"] as? [CatalogFields], items.count <= Self.pageSize,
              let next = reply["next"] else { throw ListenerCatalogError.invalidReply }
        if channel.profile == .listening {
            guard Set(reply.keys).isSubset(of: ["items", "next", "display_generation"]) else {
                throw ListenerCatalogError.invalidReply
            }
        }
        let display = reply["display_generation"] as? String
        if reply["display_generation"] != nil {
            guard let display, hex(display, length: 64), !items.isEmpty else {
                throw ListenerCatalogError.invalidReply
            }
        }
        let page = UUID()
        var rows = [ListenerRow]()
        rows.reserveCapacity(items.count)
        var ids = Set<String>()
        var last = after
        var revision: ListenerPage.Revision?
        for fields in items {
            guard let stamp = fields["catalog_generation"] as? String, hex(stamp, length: 64),
                  fields["tags"] == nil else { throw ListenerCatalogError.invalidReply }
            if let marker = fields["source_tags_only"] {
                guard display == nil, let flag = marker as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else {
                    throw ListenerCatalogError.invalidReply
                }
            }
            let current = ListenerPage.Revision(catalog: stamp, display: display,
                                                sourceOnly: fields["source_tags_only"] != nil)
            if channel.profile == .listening { try projection(fields, detail: false) }
            let item = try CatalogItem(fields)
            guard revision == nil || revision == current, ids.insert(item.track).inserted,
                  item.sequence > last else { throw ListenerCatalogError.invalidReply }
            revision = current
            last = item.sequence
            rows.append(ListenerRow(page: page, item: item))
        }
        guard next is NSNull || (items.count == Self.pageSize && positive(next) == last) else {
            throw ListenerCatalogError.invalidReply
        }
        return (page, rows, next is NSNull ? nil : last, revision, max(bytes, ListenerSearchWindow.minimumCharge))
    }

    private func verify(_ old: ListenerPage, against fresh: Batch) throws {
        guard fresh.revision == old.revision, fresh.next == old.next,
              fresh.rows.count == old.rows.count else { throw ListenerCatalogError.changed }
        for (prior, new) in zip(old.rows, fresh.rows) {
            let a = prior.item, b = new.item
            guard a.matches(b), a.digest == b.digest, a.sourceOnly == b.sourceOnly,
                  a.title.utf8.elementsEqual(b.title.utf8), a.artist.utf8.elementsEqual(b.artist.utf8),
                  a.album.utf8.elementsEqual(b.album.utf8) else { throw ListenerCatalogError.changed }
        }
    }

    // An older row is only a display hint. Fetch the page again on this
    // channel and compare the full ordered projection before selecting.
    func revisit(_ old: ListenerPage, from current: ListenerPage,
                 afterReplaying prefix: ArraySlice<ListenerPage> = []) throws -> ListenerPage {
        guard old.visit == visit, current.visit == visit,
              old.number < current.number, old.query.utf8.elementsEqual(current.query.utf8),
              let revision = old.revision, revision == current.revision,
              old.firstEnd == current.firstEnd, old.next != nil else { throw ListenerCatalogError.stale }
        // Outside the peer's recent cursor window, reacquire from zero.
        // Every intervening page must be the original ordered projection.
        if !prefix.isEmpty {
            guard prefix.count + 1 == old.number, prefix.first?.after == 0,
                  prefix.last?.next == old.after else { throw ListenerCatalogError.stale }
        } else if current.number > ListenerSearchWindow.history, old.number > 1 {
            throw ListenerCatalogError.stale
        }
        try gate.begin(selection: current.id)
        do {
            try checkBinding()
            var issued: UInt64? = 0
            for (index, page) in prefix.enumerated() {
                guard page.visit == visit, page.revision == revision,
                      page.number == index + 1, page.after == issued, page.next != nil,
                      page.query.utf8.elementsEqual(old.query.utf8), page.firstEnd == old.firstEnd
                else { throw ListenerCatalogError.stale }
                let hop = try fetch(page.query, after: page.after)
                try verify(page, against: hop)
                issued = hop.next
            }
            let fresh = try fetch(old.query, after: old.after)
            try verify(old, against: fresh)
            try checkBinding()
            try gate.finish(page: fresh.id, pinned: channel.profile == .listening ? revision.catalog : nil)
            return ListenerPage(visit: visit, id: fresh.id, rows: fresh.rows, query: old.query,
                                rechecked: old.id, charge: old.charge, number: old.number,
                                restarted: old.restarted, after: old.after, next: fresh.next, firstEnd: old.firstEnd,
                                history: old.history, revision: revision)
        } catch {
            retire()
            throw error
        }
    }

    func prepare(_ row: ListenerRow) throws -> ListenerRecording {
        guard row.playable else { throw ListenerCatalogError.unsupported }
        try gate.begin(selection: row.page)
        do {
            let (reply, _) = try request(["op": "detail", "protocol": 1, "track": row.item.track, "prepare": true])
            guard reply["catalog_generation"] == nil,
                  reply["tags"] is CatalogFields || reply["tags"] is NSNull else {
                throw ListenerCatalogError.invalidReply
            }
            if channel.profile == .listening {
                try projection(reply, detail: true)
                guard (reply["source_tags_only"] != nil) == row.item.sourceOnly else {
                    throw ListenerCatalogError.stale
                }
            }
            let detail = try CatalogItem(reply)
            guard !detail.digest.isEmpty, row.item.matches(detail) else { throw ListenerCatalogError.stale }
            try checkBinding()
            try channel.bind(track: detail.track, digest: detail.digest, bytes: detail.bytes)
            let recording = ListenerRecording(channel: channel, row: row, track: detail.track,
                                              digest: detail.digest, bytes: detail.bytes)
            try checkBinding()
            guard recording.active else { throw ListenerCatalogError.retired }
            gate.retire()
            return recording
        } catch {
            retire()
            throw error
        }
    }

    // Projected listening replies have no raw tags or sibling context.
    private func projection(_ fields: CatalogFields, detail: Bool) throws {
        var allowed: Set<String> = ["id", "seq", "version", "sha256", "size", "mime",
                                    "title", "artist", "album", "audio", detail ? "tags" : "catalog_generation"]
        if let marker = fields["source_tags_only"] {
            guard let value = marker as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID(), value.boolValue
            else { throw ListenerCatalogError.invalidReply }
            allowed.insert("source_tags_only")
        }
        guard Set(fields.keys) == allowed, !detail || fields["tags"] is NSNull,
              let audio = fields["audio"] as? CatalogFields,
              Set(audio.keys) == ["codec", "channels", "sample_rate", "bits"]
        else { throw ListenerCatalogError.invalidReply }
    }

    private func retire() {
        gate.retire()
        channel.cancel()
    }

    private func request(_ fields: CatalogFields) throws -> (CatalogFields, Int) {
        let message = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) + Data([10])
        try checkBinding()
        let line = try channel.exchange(message, limit: Self.replyLimit)
        try checkBinding()
        guard (2...Self.replyLimit).contains(line.count), line.last == 10,
              let count = ListenerProbe.fieldCount(line.dropLast(), integersOnly: false),
              let envelope = try? JSONSerialization.jsonObject(with: line) as? CatalogFields,
              count == fieldCount(envelope), envelope.count == 2,
              let ok = envelope["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), ok.boolValue,
              let result = envelope["result"] as? CatalogFields else { throw ListenerCatalogError.invalidReply }
        return (result, line.count)
    }

    // Protect only this state. Never hold the lock across a request, parser
    // or cancellation. One pending exchange prevents relabelling a reply.
    private final class Gate: @unchecked Sendable {
        private enum State { case ready(UUID?), pending, retired }
        private let lock = NSLock()
        private var state = State.ready(nil)
        private var generation: String?

        func begin(selection: UUID? = nil) throws {
            try lock.withLock {
                switch state {
                case .pending: throw ListenerCatalogError.busy
                case .retired: throw ListenerCatalogError.retired
                case .ready(let page):
                    if let selection, page != selection { throw ListenerCatalogError.stale }
                    state = .pending
                }
            }
        }

        // A new query may legitimately be empty. Keep the first observed
        // generation across all queries until this grant retires.
        func finish(page: UUID, pinned: String?) throws {
            try lock.withLock {
                guard case .pending = state else { throw ListenerCatalogError.retired }
                if let pinned {
                    guard generation == nil || generation == pinned else { throw ListenerCatalogError.changed }
                    generation = pinned
                }
                state = .ready(page)
            }
        }

        func retire() { lock.withLock { state = .retired } }
    }
}

private typealias CatalogFields = [String: Any]

// Foundation coalesces duplicate keys, including escaped aliases. Compare
// all decoded field counts to the raw count, including ignored metadata.
// The wire scan has already bounded depth before Foundation decodes it.
private func fieldCount(_ value: Any) -> Int {
    if let object = value as? CatalogFields {
        return object.values.reduce(object.count) { $0 + fieldCount($1) }
    }
    if let list = value as? [Any] { return list.reduce(0) { $0 + fieldCount($1) } }
    return 0
}

private func hex(_ value: String, length: Int) -> Bool {
    value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

// Do not coerce booleans, decimal values or exponents into wire integers.
// Durations in the same envelope may legitimately have a fractional part.
private func positive(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber,
          ["i", "s", "l", "q", "Q", "I", "S", "L"].contains(String(cString: number.objCType)),
          let integer = UInt64(number.stringValue), (1..<(1 << 53)).contains(integer) else { return nil }
    return integer
}

fileprivate struct CatalogItem: Sendable {
    let track, title, artist, album, mime, version, digest, codec: String
    let bytes, sequence, rate, channels: UInt64
    let bits: UInt64?
    let sourceOnly: Bool

    var playable: Bool {
        guard (8_000...192_000).contains(rate), (1...2).contains(channels) else { return false }
        if mime == "audio/flac" {
            return codec == "flac" && channels == 2 && (bits == 16 || bits == 24) &&
                (43...4_294_967_303).contains(bytes) && mpx_stream_flac_available()
        }
        return mime == "audio/wav" && (44...4_294_967_303).contains(bytes) &&
            ((bits == 16 && codec == "pcm_s16le") || (bits == 24 && codec == "pcm_s24le"))
    }

    func matches(_ other: CatalogItem) -> Bool {
        track == other.track && bytes == other.bytes && version == other.version &&
        (digest.isEmpty || digest == other.digest) && sequence == other.sequence &&
        title == other.title && artist == other.artist && album == other.album &&
        mime == other.mime && codec == other.codec && rate == other.rate &&
        channels == other.channels && bits == other.bits
    }

    fileprivate init(_ fields: CatalogFields) throws {
        guard let track = fields["id"] as? String, hex(track, length: 32),
              let version = fields["version"] as? String, hex(version, length: 64),
              let digest = fields["sha256"] as? String, digest.isEmpty || hex(digest, length: 64),
              let bytes = positive(fields["size"]), let sequence = positive(fields["seq"]),
              let mime = fields["mime"] as? String, mime.hasPrefix("audio/"),
              let title = fields["title"] as? String,
              let artist = fields["artist"] as? String, let album = fields["album"] as? String,
              let audio = fields["audio"] as? CatalogFields, let codec = audio["codec"] as? String,
              let rate = positive(audio["sample_rate"]), let channels = positive(audio["channels"]),
              audio["bits"] is NSNull || positive(audio["bits"]) != nil,
              [mime, codec].allSatisfy({ text in
                  (1...128).contains(text.utf8.count) &&
                      !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else { throw ListenerCatalogError.invalidReply }
        sourceOnly = fields["source_tags_only"] != nil
        self.track = track
        self.title = title
        self.artist = artist
        self.album = album
        self.version = version
        self.digest = digest
        self.bytes = bytes
        self.sequence = sequence
        self.mime = mime
        self.codec = codec
        self.rate = rate
        self.channels = channels
        bits = positive(audio["bits"])
    }
}

extension ListenerPage {
    func matchesDisplayGeneration(_ generation: String) -> Bool {
        revision?.catalog == generation
    }
}
