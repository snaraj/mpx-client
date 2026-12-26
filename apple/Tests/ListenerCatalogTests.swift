import Foundation

/// One short script per grant. No device, transport or media file involved.
private final class CatalogScript: ListenerChannel, @unchecked Sendable {
    let library: String
    let session: UInt8
    private let lock = NSLock()
    private let replies: [Data]
    private let endAt: Int?
    private var live = true
    private var sent = [Data]()
    private var key: UInt64
    var server: UInt64 { lock.withLock { key } }
    var active: Bool { lock.withLock { live } }
    var requests: [Data] { lock.withLock { sent } }

    init(_ replies: [Data], server: UInt64 = 1, library: String = "demo",
         session: UInt8 = 2, endAt: Int? = nil) {
        self.replies = replies
        self.library = library
        self.session = session
        self.key = server
        self.endAt = endAt
    }

    func exchange(_ request: Data, limit: Int) throws -> Data {
        lock.withLock {
            precondition(live && sent.count < replies.count)
            precondition(request.last == 10 && !request.dropLast().contains(10))
            precondition(limit == (sent.count < 2 ? 65_536 : 1_048_576))
            sent.append(request)
            if sent.count == endAt { live = false }
            return replies[sent.count - 1]
        }
    }

    func cancel() { lock.withLock { live = false } }
    func onRetire(_ handler: @escaping @Sendable () -> Void) { }
    func changeSource() { lock.withLock { key += 1 } }
}

enum ListenerCatalogTests {
    static func run() throws {
        func transcript(_ name: String) throws -> [Data] {
            let url = URL(fileURLWithPath: "fixtures/" + name + "-v1.jsonl")
            return try Data(contentsOf: url).split(separator: 10).map { line in
                let row = try JSONSerialization.jsonObject(with: line) as! [String: Any]
                return try JSONSerialization.data(withJSONObject: row["reply"]!,
                                                  options: [.sortedKeys, .withoutEscapingSlashes]) + Data([10])
            }
        }
        let playlist = try transcript("playlist")
        let listener = try transcript("listener")
        let caps = playlist[0], snapshot = listener[5], page = playlist[2], detail = playlist[18]
        let handshake = [caps, snapshot]
        func replace(_ base: Data, _ from: String, _ to: String) -> Data {
            let text = String(decoding: base, as: UTF8.self)
            precondition(text.contains(from))
            return Data(text.replacingOccurrences(of: from, with: to).utf8)
        }
        func fails(_ expected: ListenerCatalogError, at source: UInt = #line,
                   _ operation: () throws -> Void) {
            do {
                try operation()
                preconditionFailure("Accepted case at \(source)")
            } catch {
                precondition((error as? ListenerCatalogError) == expected, "Wrong error at \(source)")
            }
        }

        let slot = replace(snapshot, #""session":2"#, #""session":7"#)
        let alternate = CatalogScript([replace(playlist[1], #""session":2"#, #""session":7"#),
                                       slot, playlist[3], playlist[22]], library: "alternate", session: 7)
        let other = try ListenerCatalog(channel: alternate)
        let otherRows = try other.search("")
        let selected = try other.prepare(otherRows[0])
        precondition(selected.bytes == 705644 && selected.active)
        precondition(String(decoding: alternate.requests[1], as: UTF8.self) ==
            "{\"op\":\"state\",\"protocol\":1,\"session\":7}\n")
        for bad in [CatalogScript([listener[2]]), CatalogScript([playlist[1]]),
                    CatalogScript([caps, slot]), CatalogScript([], session: 9),
                    CatalogScript([], library: "unsafe value")] {
            fails(.invalidReply) { _ = try ListenerCatalog(channel: bad) }
            precondition(!bad.active)
        }

        let script = CatalogScript(handshake + [page, page, detail])
        let catalog = try ListenerCatalog(channel: script)
        let peer = try ListenerCatalog(channel: CatalogScript(handshake + [page], server: 2))
        let old = try catalog.search("silence")
        let rows = try catalog.search("quote\" and \\")
        let sameID = try peer.search("")
        precondition(rows.count == 1 && rows[0].title == "silence" && rows[0].artist == "Unknown artist")
        precondition(rows[0].playable && rows[0].album == "media" && rows[0].mime == "audio/wav")
        precondition(old[0].id != rows[0].id && sameID[0].id != rows[0].id)
        var layout = mpx_wave_layout()
        layout.binding.bytes = 705644
        layout.rate = 44100
        layout.frames = 176400
        layout.channels = 2
        layout.bits = 16
        let expected = try Format(layout: layout)
        layout.rate = 48000
        let mismatch = try Format(layout: layout)
        precondition(rows[0].matches(expected) && !rows[0].matches(mismatch))
        for foreign in [old[0], sameID[0], otherRows[0]] {
            fails(.stale) { _ = try catalog.prepare(foreign) }
        }
        precondition(script.requests.count == 4)
        let recording = try catalog.prepare(rows[0])
        precondition(recording.active && recording.row.id == rows[0].id && recording.bytes == 705644)
        fails(.retired) { _ = try catalog.search("") }
        fails(.retired) { _ = try catalog.prepare(rows[0]) }
        precondition(script.active && script.requests.count == 5)
        let search = try JSONSerialization.jsonObject(with: script.requests[3]) as! [String: Any]
        precondition(search.count == 4 && search["protocol"] as? Int == 1 && search["limit"] as? Int == 32 &&
                     search["op"] as? String == "search" && search["query"] as? String == "quote\" and \\")
        precondition(String(decoding: script.requests[4], as: UTF8.self) ==
            "{\"op\":\"detail\",\"prepare\":true,\"protocol\":1,\"track\":\"1f7bb562ce9e939ccf155126ac4e4525\"}\n")

        let digest = "0a90d04342bfc159bae46c1dfd351be1d646c6378b5d60b7aee3c722b48c38db"
        let changed = String(repeating: "0", count: 64)
        for altered in [playlist[21], playlist[22], replace(detail, "705644", "705643"),
                        replace(detail, digest, changed), replace(detail, digest, ""),
                        replace(detail, "silence", "another"), replace(detail, "audio/wav", "audio/flac"),
                        replace(detail, "44100", "48000")] {
            let transport = CatalogScript(handshake + [page, altered])
            let session = try ListenerCatalog(channel: transport)
            let row = try session.search("")[0]
            fails(.stale) { _ = try session.prepare(row) }
            precondition(!transport.active)
            fails(.retired) { _ = try session.prepare(row) }
        }

        let malformed = [
            Data(page.dropLast()), page + Data([10]), page + detail, listener[7], detail,
            replace(page, #""ok":true"#, #""ok":1"#),
            replace(page, #""id":"#, #""i\u0064":"x","id":"#),
            replace(page, #""size":705644"#, #""size":true"#),
            replace(page, "705644", "705644.0"), replace(page, "705644", "705644e0"),
            replace(page, "705644", "9007199254740992"), replace(page, "705644", "-1"),
            replace(page, digest, "X"), replace(page, #""sha256":"\#(digest)""#, #""sha256":null"#),
            replace(page, #""next":null"#, #""next":1"#), replace(page, "]", ",]"),
            Data(repeating: 32, count: 1_048_576) + page
        ]
        for reply in malformed {
            let channel = CatalogScript(handshake + [reply])
            let session = try ListenerCatalog(channel: channel)
            fails(.invalidReply) { _ = try session.search("") }
            precondition(!channel.active)
        }

        // A reply may arrive after the grant or source was retired.
        for n in 1...4 {
            let channel = CatalogScript(handshake + [page, detail], endAt: n)
            fails(.retired) {
                let session = try ListenerCatalog(channel: channel)
                let row = try session.search("")[0]
                _ = try session.prepare(row)
            }
            precondition(channel.requests.count == n && !channel.active)
        }
        let switching = CatalogScript(handshake + [page])
        let session = try ListenerCatalog(channel: switching)
        let row = try session.search("")[0]
        switching.changeSource()
        fails(.retired) { _ = try session.prepare(row) }
        precondition(switching.requests.count == 3 && !switching.active)

        try checkPages(handshake, page, detail)
    }

    private static func checkPages(_ handshake: [Data], _ page: Data, _ detail: Data) throws {
        typealias Fields = [String: Any]
        let envelope = try JSONSerialization.jsonObject(with: page) as! Fields
        let result = envelope["result"] as! Fields
        let wav = (result["items"] as! [Fields])[0]
        func makePage(_ items: [Fields], next: Any = NSNull()) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["ok": true, "result": ["items": items, "next": next]]) + Data([10])
        }
        func item(_ n: Int) -> Fields {
            var copy = wav
            copy["id"] = String(format: "%032x", n)
            copy["seq"] = n
            return copy
        }
        var deferred = wav
        deferred["sha256"] = ""
        var mp3 = item(2)
        mp3["mime"] = "audio/mpeg"
        mp3["audio"] = ["codec": "mp3", "bits": NSNull(), "channels": 2, "sample_rate": 44100, "duration": 2.3] as Fields
        var flac = item(3)
        flac["mime"] = "audio/flac"
        flac["title"] = ""
        flac["audio"] = ["codec": "flac", "bits": 24, "channels": 2, "sample_rate": 96000] as Fields
        let mixed = try makePage([deferred, mp3, flac])
        let full = (1...32).map(item)
        let channel = try CatalogScript(handshake + [makePage([]), makePage(full, next: 32), mixed, detail])
        let session = try ListenerCatalog(channel: channel)
        for query in ["\n", String(repeating: "a", count: 257)] {
            do { _ = try session.search(query); preconditionFailure() }
            catch ListenerCatalogError.invalidQuery { }
        }
        let empty = try session.search(String(repeating: "猫", count: 256))
        let all = try session.search("")
        precondition(empty.isEmpty && all.count == 32)
        let rows = try session.search("")
        precondition(rows.count == 3 && rows[0].playable && !rows[1].playable && !rows[2].playable)
        precondition(rows[2].title == "Untitled recording")
        do { _ = try session.prepare(rows[1]); preconditionFailure() }
        catch ListenerCatalogError.unsupported { }
        let track = try session.prepare(rows[0])
        precondition(track.active && channel.requests.count == 6)

        var inherited = item(2)
        inherited["id"] = wav["id"]
        var different = item(2)
        different["catalog_generation"] = String(repeating: "e", count: 64)
        for invalid in [[wav, inherited], [wav, different], full + [item(33)], [item(2), wav]] {
            let script = try CatalogScript(handshake + [makePage(invalid)])
            let catalog = try ListenerCatalog(channel: script)
            do { _ = try catalog.search(""); preconditionFailure() }
            catch ListenerCatalogError.invalidReply { }
            precondition(!script.active)
        }
    }
}
