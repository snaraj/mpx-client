import Foundation

enum ListenerCatalogError: Error, Equatable {
    case invalidReply, stale, unsupported, invalidQuery, busy, retired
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

/// Use on a blocking worker. Each instance owns exactly one already
/// authenticated observer channel until a recording takes it over.
final class ListenerCatalog: Sendable {
    private let channel: any ListenerChannel
    private let server: UInt64
    private let library: String
    private let session: UInt8
    private let gate = Gate()
    static let pageSize = 32
    private static let replyLimit = 1_048_576

    init(channel: any ListenerChannel) throws {
        self.channel = channel
        server = channel.server
        library = channel.library
        session = channel.session
        do {
            var probe = ListenerProbe(library: library, session: session)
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
        guard Self.accepts(query) else { throw ListenerCatalogError.invalidQuery }
        try gate.begin()
        do {
            let reply = try request(["op": "search", "protocol": 1, "query": query, "limit": Self.pageSize])
            guard let items = reply["items"] as? [CatalogFields], items.count <= Self.pageSize,
                  let next = reply["next"] else { throw ListenerCatalogError.invalidReply }
            let page = UUID()
            var rows = [ListenerRow]()
            var ids = Set<String>()
            var last: UInt64 = 0
            var generation: String?
            for fields in items {
                guard let stamp = fields["catalog_generation"] as? String, hex(stamp, length: 64),
                      generation == nil || generation == stamp, fields["tags"] == nil else {
                    throw ListenerCatalogError.invalidReply
                }
                let item = try CatalogItem(fields)
                guard ids.insert(item.track).inserted, item.sequence > last else {
                    throw ListenerCatalogError.invalidReply
                }
                generation = stamp
                last = item.sequence
                rows.append(ListenerRow(page: page, item: item))
            }
            guard next is NSNull || (items.count == Self.pageSize && positive(next) == last) else {
                throw ListenerCatalogError.invalidReply
            }
            try checkBinding()
            gate.finish(page: page)
            return rows
        } catch {
            retire()
            throw error
        }
    }

    func prepare(_ row: ListenerRow) throws -> ListenerRecording {
        guard row.playable else { throw ListenerCatalogError.unsupported }
        try gate.begin(selection: row.page)
        do {
            let reply = try request(["op": "detail", "protocol": 1, "track": row.item.track, "prepare": true])
            guard reply["catalog_generation"] == nil,
                  reply["tags"] is CatalogFields || reply["tags"] is NSNull else {
                throw ListenerCatalogError.invalidReply
            }
            let detail = try CatalogItem(reply)
            guard !detail.digest.isEmpty, row.item.matches(detail) else { throw ListenerCatalogError.stale }
            try checkBinding()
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

    private func retire() {
        gate.retire()
        channel.cancel()
    }

    private func request(_ fields: CatalogFields) throws -> CatalogFields {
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
        return result
    }

    // Protect only this state. Never hold the lock across a request, parser
    // or cancellation. One pending exchange prevents relabelling a reply.
    private final class Gate: @unchecked Sendable {
        private enum State { case ready(UUID?), pending, retired }
        private let lock = NSLock()
        private var state = State.ready(nil)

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

        func finish(page: UUID?) { lock.withLock { state = .ready(page) } }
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

    var playable: Bool {
        mime == "audio/wav" && (44...4_294_967_303).contains(bytes) &&
            (8_000...192_000).contains(rate) && (1...2).contains(channels) &&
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
