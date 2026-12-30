import Foundation

/// One short script per grant. No device, transport or media file involved.
private final class CatalogScript: ListenerChannel, @unchecked Sendable {
    let profile: ListenerProbe.Profile
    let library: String
    let session: UInt8
    private let lock = NSLock()
    private let replies: [Data]
    private let endAt: Int?
    private var live = true
    private var sent = [Data]()
    private var key: UInt64
    private var step = ListenerRequest.Step.capabilities
    private let rejectBind: Bool
    var admission: ListenerRequest.Step { lock.withLock { step } }
    var server: UInt64 { lock.withLock { key } }
    var active: Bool { lock.withLock { live } }
    var requests: [Data] { lock.withLock { sent } }

    init(_ replies: [Data], server: UInt64 = 1, library: String = "demo",
         session: UInt8 = 2, endAt: Int? = nil, profile: ListenerProbe.Profile = .observer,
         rejectBind: Bool = false) {
        self.profile = profile
        self.rejectBind = rejectBind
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
            if profile == .listening {
                guard let allowed = ListenerRequest(request, limit: limit, session: session, step: step)
                else { preconditionFailure("Catalog request rejected by listening transport") }
                step = allowed.next
            }
            sent.append(request)
            if sent.count == endAt { live = false }
            return replies[sent.count - 1]
        }
    }

    func bind(track: String, digest: String, bytes: UInt64) throws {
        guard profile == .listening else { return }
        try lock.withLock {
            precondition(live && step == .preparing(track))
            if rejectBind { throw ListenerCatalogError.retired }
            step = .ranges(track, digest, bytes)
        }
    }

    func cancel() { lock.withLock { live = false } }
    func onRetire(_ handler: @escaping @Sendable () -> Void) { }
    func changeSource() { lock.withLock { key += 1 } }
}

enum ListenerCatalogTests {
    private static func fails(_ expected: ListenerCatalogError, at source: UInt = #line,
                              _ operation: () throws -> Void) {
        do {
            try operation()
            preconditionFailure("Accepted case at \(source)")
        } catch {
            precondition((error as? ListenerCatalogError) == expected, "Wrong error at \(source)")
        }
    }

    private static func playerGestures() {
        let selection = UUID()
        for minimizing in [true, false] {
            let rest: CGFloat = minimizing ? 1 : 0
            precondition(!GalleryPull.blockNewTouches(expanded: minimizing, fraction: rest, pulling: false))
            precondition(GalleryPull.blockNewTouches(expanded: minimizing, fraction: rest, pulling: true))
            precondition(GalleryPull.blockNewTouches(expanded: minimizing, fraction: 0.5, pulling: false))
            precondition(GalleryPull.blockNewTouches(expanded: minimizing, fraction: 1 - rest, pulling: false))
            let sign: CGFloat = minimizing ? 1 : -1
            func pull(_ y: CGFloat, sideways: CGFloat = 0) -> GalleryPull? {
                GalleryPull(selection: selection, minimizing: minimizing,
                            translation: CGSize(width: sideways, height: sign * y))
            }
            precondition(pull(-200) == nil && pull(0) == nil)
            precondition(pull(90, sideways: -125) == nil && pull(90, sideways: 125) == nil)
            let short = pull(28)!, committed = pull(170)!
            precondition(committed.selection == selection && committed.minimizing == minimizing)

            // A second finger must not reach a row when the first crosses its origin.
            func drag(_ y: CGFloat, from previous: GalleryPull?) -> GalleryPull? {
                GalleryPull.tracking(selection: selection, minimizing: minimizing,
                                     translation: CGSize(width: 4, height: sign * y), previous: previous)
            }
            precondition(drag(-16, from: nil) == nil)
            for y: CGFloat in [-16, 0, 3] {
                let reversed = drag(y, from: committed)
                precondition(reversed?.travel == 0)
                precondition(GalleryPull.blockNewTouches(expanded: minimizing, fraction: rest, pulling: reversed != nil))
                precondition(reversed?.commits(height: 650, projected: sign * 200) == false)
                precondition(drag(52, from: reversed)?.travel == 52)
            }
            precondition(GalleryPull.tracking(selection: UUID(), minimizing: minimizing,
                                              translation: CGSize(width: 0, height: 0), previous: committed) == nil)
            precondition(GalleryPull.tracking(selection: selection, minimizing: !minimizing,
                                              translation: CGSize(width: 0, height: 0), previous: committed) == nil)

            precondition(!short.commits(height: 650, projected: sign * 250))
            precondition(committed.commits(height: 650, projected: sign * 180))
            precondition(!committed.commits(height: 650, projected: sign * 20))
            precondition(!pull(60)!.commits(height: 320, projected: sign * 180))
            precondition(pull(75)!.commits(height: 320, projected: sign * 90))
        }
    }

    private static func sourceSearch() {
        for browsing in [false, true] {
            var input = GallerySearchDraft()
            input.text = "Blue"
            for edit in ["\nBlue", "Bl\nue", "Blue\n", "Bl\r\nue", "B\r lue", "Bl\u{2028}ue"] {
                precondition(!input.edit(edit))
                precondition(!input.pending && input.resume(local: false) == nil)
                precondition(input.edit("Blue"))
            }
            precondition(!input.edit("Blue\nMoon") && input.text == "Blue Moon")
            precondition(input.edit("Blue"))
            precondition(input.submit(local: false, browsing: true) == nil && input.pending)
            precondition(!input.edit("Bl\nue") && input.text == "Blue" && !input.pending)
            precondition(input.resume(local: false) == nil)
            for edit in ["\nBlue", "Bl\nue", "Blue\n", "Bl\r\nue", "B\rue", "Blues"] {
                input.text = edit
                precondition(input.text == edit && !input.pending)
                precondition(input.resume(local: false) == nil)
                input.text = "Blue"
            }
            precondition(input.submit(local: true, browsing: browsing) == nil && !input.pending)
            let now = input.submit(local: false, browsing: browsing)
            precondition(input.pending == browsing)
            let later = input.resume(local: false)
            precondition([now, later].compactMap { $0 } == ["Blue"])
            precondition(!input.pending && input.resume(local: false) == nil)
        }

        var input = GallerySearchDraft()
        input.text = "Blue"
        precondition(input.submit(local: false, browsing: true) == nil && input.pending)
        input.text = "Bl\nue"
        precondition(!input.pending && input.submit(local: false, browsing: false) == nil)
        input.text = "Blue"
        precondition(input.resume(local: false) == nil)
        input.text = "é"
        precondition(input.submit(local: false, browsing: true) == nil && input.pending)
        input.text = "e\u{301}"
        precondition(input.resume(local: false) == nil)
        precondition(input.submit(local: false, browsing: true) == nil)
        precondition(input.resume(local: true) == nil && !input.pending)
    }

    @MainActor static func run() async throws {
        playerGestures()
        sourceSearch()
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

        try await checkPages(handshake, page, detail)
        try checkListening(caps, snapshot)
    }

    // MPX #92 restricts the observer to an empty session, projected results
    // and one prepared original. Exercise the real request filter without I/O.
    private static func checkListening(_ observer: Data, _ snapshot: Data) throws {
        typealias Fields = [String: Any]
        func reply(_ result: Fields) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["ok": true, "result": result]) + Data([10])
        }
        let caps = try reply(["audio": "MPX1", "controller": NSNull(), "library": "demo",
                              "protocol": 1, "session": 2, "scopes": ["catalog.read", "session.observe", "audio.read"]])
        let handshake = [caps, snapshot]
        let state = (try JSONSerialization.jsonObject(with: snapshot) as! Fields)["result"] as! Fields
        let id = String(repeating: "1", count: 32)
        let hash = String(repeating: "a", count: 64)
        let version = String(repeating: "b", count: 64)
        let stamp = String(repeating: "c", count: 64)
        let display = String(repeating: "d", count: 64)
        let audio: Fields = ["codec": "pcm_s16le", "channels": 2, "bits": 16, "sample_rate": 44100]
        let copy: Fields = ["id": id, "seq": 99, "version": version, "sha256": hash, "size": 705644,
                            "mime": "audio/wav", "title": "Silence", "artist": "Test", "album": "Demo", "audio": audio]
        let row = copy.merging(["catalog_generation": stamp]) { _, new in new }
        let detail = copy.merging(["tags": NSNull()]) { _, new in new }
        func page(_ item: Fields) throws -> Data { try reply(["items": [item], "next": NSNull()]) }

        for bad in [CatalogScript([observer], profile: .listening), CatalogScript([caps])] {
            fails(.invalidReply) { _ = try ListenerCatalog(channel: bad) }
            precondition(!bad.active && bad.requests.count == 1)
        }
        // Each would be legal for a general observer, including an opaque revision.
        let observerStates: [Fields] = [
            ["rev": 1, "queue": [id], "session_rev": id + ".1"],
            ["rev": 1, "occurrence": 1, "track": id, "session_rev": id + ".1"],
            ["rev": 1, "session_rev": id + ".1"], ["session_rev": "opaque"],
            ["session_rev": id + ".1"], ["session_rev": String(repeating: "A", count: 32) + ".0"]
        ]
        for change in observerStates {
            let altered = try reply(state.merging(change) { _, new in new })
            _ = try ListenerCatalog(channel: CatalogScript([observer, altered]))
            let bad = CatalogScript([caps, altered], profile: .listening)
            fails(.invalidReply) { _ = try ListenerCatalog(channel: bad) }
            precondition(!bad.active && bad.requests.count == 2)
        }

        let full = (1...32).map { index -> Fields in
            var entry = row
            entry["id"] = String(format: "%032x", index)
            entry["seq"] = index * 3
            return entry
        }
        let firstPage = try reply(["items": full, "next": 96])
        for originalTags in [false, true] {
            var start = full, selected = row, prepared = detail
            var first: Fields = ["next": 96], last: Fields = ["next": NSNull()]
            if originalTags {
                for index in start.indices { start[index]["source_tags_only"] = true }
                selected["source_tags_only"] = true
                prepared["source_tags_only"] = true
                selected["sha256"] = "" // A digest may be deferred until prepare.
            } else {
                first["display_generation"] = display
                last["display_generation"] = display
            }
            first["items"] = start
            last["items"] = [selected]
            let script = try CatalogScript(handshake + [reply(first), reply(last), reply(prepared)], profile: .listening)
            let catalog = try ListenerCatalog(channel: script)
            let initial = try catalog.load(.search("silence"))
            let current = try catalog.load(.next(initial))
            precondition(initial.rows.count == 32 && initial.hasNext && !current.hasNext)
            precondition(current.rows.count == 1 && current.sourceTagsOnly == originalTags && !current.restarted)
            fails(.stale) { _ = try catalog.prepare(initial.rows[0]) }
            precondition(script.admission == .search && script.requests.count == 4)
            let recording = try catalog.prepare(current.rows[0])
            precondition(recording.active && recording.row.id == current.rows[0].id && recording.bytes == 705644)
            precondition(script.admission == .ranges(id, hash, 705644))
            fails(.retired) { _ = try catalog.prepare(current.rows[0]) }
            fails(.retired) { _ = try catalog.search("") }
            let requests = script.requests.map { String(decoding: $0, as: UTF8.self) }
            precondition(requests == [
                "{\"op\":\"capabilities\",\"protocol\":1}\n",
                "{\"op\":\"state\",\"protocol\":1,\"session\":2}\n",
                "{\"limit\":32,\"op\":\"search\",\"protocol\":1,\"query\":\"silence\"}\n",
                "{\"after\":96,\"limit\":32,\"op\":\"search\",\"protocol\":1,\"query\":\"silence\"}\n",
                "{\"op\":\"detail\",\"prepare\":true,\"protocol\":1,\"track\":\"\(id)\"}\n"
            ])
        }

        var drift = row
        drift["catalog_generation"] = display
        let empty = try reply(["items": [Fields](), "next": NSNull()])
        for continuation in [false, true] {
            let between = continuation ? [] : [empty]
            let script = try CatalogScript(handshake + [firstPage] + between + [page(drift)], profile: .listening)
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(""))
            if !continuation {
                let noMatches = try catalog.search("absent")
                precondition(noMatches.isEmpty)
            }
            fails(.changed) { _ = try catalog.load(continuation ? .next(first) : .search("new")) }
            precondition(!script.active && script.requests.count == 4 + between.count)
        }

        var extended = audio
        extended["duration"] = 4
        var invalid = try [reply(["items": [row], "next": NSNull(), "context": [Fields]()])]
        let additions: [Fields] = [["tags": NSNull()], ["cover": NSNull()], ["audio": extended]]
        for change in additions {
            invalid.append(try page(row.merging(change) { _, new in new }))
        }
        for response in invalid {
            let script = CatalogScript(handshake + [response], profile: .listening)
            let catalog = try ListenerCatalog(channel: script)
            fails(.invalidReply) { _ = try catalog.search("") }
            precondition(!script.active && script.requests.count == 3)
        }
        let cases: [(Fields, ListenerCatalogError)] = [
            (["tags": Fields()], .invalidReply), (["cover": NSNull()], .invalidReply),
            (["audio": extended], .invalidReply), (["source_tags_only": 1], .invalidReply),
            (["source_tags_only": true], .stale), (["sha256": version], .stale),
            (["version": hash], .stale), (["size": 705643], .stale), ([:], .retired)
        ]
        for (change, error) in cases {
            let result = try reply(detail.merging(change) { _, new in new })
            let script = try CatalogScript(handshake + [page(row), result], profile: .listening, rejectBind: change.isEmpty)
            let catalog = try ListenerCatalog(channel: script)
            let selected = try catalog.search("")[0]
            fails(error) { _ = try catalog.prepare(selected) }
            fails(.retired) { _ = try catalog.prepare(selected) }
            precondition(!script.active && script.admission == .preparing(id) && script.requests.count == 4)
        }
        print("PASS listening projection, pinned catalog, current-page preparation and single range binding")
    }

    @MainActor private static func checkPages(_ handshake: [Data], _ page: Data, _ detail: Data) async throws {
        typealias Fields = [String: Any]
        let envelope = try JSONSerialization.jsonObject(with: page) as! Fields
        let result = envelope["result"] as! Fields
        let wav = (result["items"] as! [Fields])[0]
        func makePage(_ items: [Fields], next: Any = NSNull(), display: Any? = nil) throws -> Data {
            var result: Fields = ["items": items, "next": next]
            result["display_generation"] = display
            return try JSONSerialization.data(withJSONObject: ["ok": true, "result": result]) + Data([10])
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
        precondition(rows.count == 3 && rows[0].playable && !rows[1].playable)
        precondition(rows[2].playable == mpx_stream_flac_available())
        if !mpx_stream_flac_available() {
            do { _ = try session.prepare(rows[2]); preconditionFailure() }
            catch ListenerCatalogError.unsupported { }
        }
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

        let query = "silence 猫"
        func requests(_ script: CatalogScript, _ offsets: [Int]) throws {
            let sent = script.requests.dropFirst(2)
            precondition(sent.count == offsets.count)
            for (line, offset) in zip(sent, offsets) {
                var fields: Fields = ["op": "search", "protocol": 1, "query": query, "limit": 32]
                if offset > 0 { fields["after"] = offset }
                let expected = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) + Data([10])
                precondition(line == expected)
            }
        }

        // Sparse sequences distinguish next from page size, row count and seq + 1.
        let start = try makePage((1...32).map { item($0 * 3) }, next: 96)
        let peer = try ListenerCatalog(channel: CatalogScript(handshake + [start]))
        let foreign = try peer.load(.search(query))
        // A tap on an older visible row is not a new playback grant. Recheck
        // its entire batch, including an unrelated, canonically equal label.
        var batch = (1...32).map { item($0 * 3) }
        batch[6]["title"] = "Résonance"
        let original = try makePage(batch, next: 96)
        let following = try makePage([item(105)])
        let foreignChannel = CatalogScript(handshake + [original])
        let unrelated = try ListenerCatalog(channel: foreignChannel).load(.search(query))
        for fault in 0...4 {
            var refreshed = batch
            switch fault {
            case 1: refreshed[6]["title"] = "Re\u{301}sonance"
            case 2: refreshed[19]["sha256"] = String(repeating: "7", count: 64)
            case 3: refreshed[12]["version"] = String(repeating: "8", count: 64)
            default: break
            }
            let reprobe = try fault == 4 ? makePage(refreshed) : makePage(refreshed, next: 96)
            let transport = CatalogScript(handshake + [original, following, reprobe])
            let catalog = try ListenerCatalog(channel: transport)
            let issued = try catalog.load(.search(query))
            let tail = try catalog.load(.next(issued))
            fails(.stale) { _ = try catalog.revisit(unrelated, from: tail) }
            if fault == 0 {
                let fresh = try catalog.revisit(issued, from: tail)
                precondition(fresh.rows.count == 32 && fresh.id != issued.id && fresh.rows[0].id != issued.rows[0].id)
                fails(.stale) { _ = try catalog.prepare(issued.rows[0]) }
                precondition(transport.active)
            } else {
                fails(.changed) { _ = try catalog.revisit(issued, from: tail) }
                precondition(!transport.active)
            }
            try requests(transport, [0, 96, 0])
        }
        print("PASS visible row recheck, cross-visit rejection, neighbor bytes and changed cursor")
        for count in [0, 1, 31, 32, 33, 64, 65] {
            let pages = try stride(from: 0, to: max(1, count), by: 32).map { offset in
                let end = min(count, offset + 32)
                let items = (offset..<end).map { item(($0 + 1) * 3) }
                if end < count { return try makePage(items, next: end * 3) }
                return try makePage(items)
            }
            let script = CatalogScript(handshake + pages + Array(pages.dropLast().reversed()))
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(query))
            fails(.stale) { _ = try catalog.load(.next(foreign)) }
            fails(.stale) { _ = try catalog.load(.previous(first)) }
            var current = first
            var offsets = [0]
            for index in pages.indices {
                if index > 0 {
                    let old = current
                    current = try catalog.load(.next(old))
                    offsets.append(index * 96)
                    // Replay the same rendered tap after the first request finished.
                    fails(.stale) { _ = try catalog.load(.next(old)) }
                    fails(.stale) { _ = try catalog.prepare(old.rows[0]) }
                }
                precondition(current.number == index + 1 && current.query == query && !current.restarted)
                precondition(current.rows.count == min(32, count - index * 32))
                precondition(current.hasPrevious == (index > 0) && current.hasNext == (index + 1 < pages.count))
            }
            fails(.stale) { _ = try catalog.load(.next(current)) }
            for index in pages.indices.dropLast().reversed() {
                current = try catalog.load(.previous(current))
                precondition(current.number == index + 1 && current.hasNext && current.id != first.id)
                offsets.append(index * 96)
            }
            if count > 32 { fails(.stale) { _ = try catalog.load(.next(first)) } }
            try requests(script, offsets)
            precondition(script.active)
        }

        // Valid drift discards that reply. The reloaded first page alone may be shown.
        let stamp = String(repeating: "a", count: 64)
        var changed = item(99), source = item(99), fresh = item(1)
        changed["catalog_generation"] = different["catalog_generation"]
        source["source_tags_only"] = true
        fresh["title"] = "Reloaded"
        different["title"] = "Reloaded"
        var freshSource = fresh
        freshSource["source_tags_only"] = true
        let emptyPage = try makePage([])
        let updated = try makePage([changed])
        for (continuation, replacement) in try [
            (updated, makePage([different])), (emptyPage, makePage([fresh])),
            (makePage([item(99)], display: stamp), makePage([fresh], display: stamp)),
            (makePage([source]), makePage([freshSource]))
        ] {
            let script = CatalogScript(handshake + [start, continuation, replacement])
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(query))
            let reset = try catalog.load(.next(first))
            precondition(reset.restarted && reset.number == 1 && reset.query == query && reset.id != first.id)
            precondition(reset.rows.map(\.title) == ["Reloaded"] && !reset.hasNext && !reset.hasPrevious)
            fails(.stale) { _ = try catalog.load(.next(first)) }
            try requests(script, [0, 96, 0])
        }
        for endAt in [nil, 4, 5] as [Int?] {
            let script = try CatalogScript(handshake + [start, updated, makePage([item(1)])], endAt: endAt)
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(query))
            fails(endAt == nil ? .changed : .retired) { _ = try catalog.load(.next(first)) }
            fails(.retired) { _ = try catalog.load(.search(query)) }
            try requests(script, endAt == 4 ? [0, 96] : [0, 96, 0])
            precondition(!script.active)
        }

        var untrusted = try [makePage([item(96)]), makePage([item(95)]), makePage([], next: 96),
                             makePage([item(99)], next: 99), makePage([source, item(100)]),
                             makePage([changed, item(100)]), makePage([source], display: stamp)]
        for value in [false, 1, NSNull(), "true"] as [Any] {
            source["source_tags_only"] = value
            untrusted.append(try makePage([source]))
        }
        for value in [NSNull(), stamp.uppercased(), String(stamp.dropLast()), 1] as [Any] {
            untrusted.append(try makePage([item(99)], display: value))
        }
        let second = (97...128).map(item)
        for cursor in [0, 127, 129, true, "128", 128.5] as [Any] {
            untrusted.append(try makePage(second, next: cursor))
        }
        for reply in untrusted {
            let script = CatalogScript(handshake + [start, reply])
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(query))
            fails(.invalidReply) { _ = try catalog.load(.next(first)) }
            try requests(script, [0, 96])
            precondition(!script.active)
        }

        for backToFirst in [false, true] {
            let script = try CatalogScript(handshake + [start, makePage([item(99)]), makePage(full, next: 32)])
            let catalog = try ListenerCatalog(channel: script)
            let first = try catalog.load(.search(query))
            fails(.stale) { _ = try catalog.load(.first(first)) }
            let next = try catalog.load(.next(first))
            fails(.invalidReply) { _ = try catalog.load(backToFirst ? .first(next) : .previous(next)) }
            precondition(!script.active)
        }

        // Compare the actual row identities with a complete stable sort.
        // The second batch inserts before, between and after existing ties.
        func titles(_ range: ClosedRange<Int>) throws -> Data {
            let names = ["Suite 2", "Suite 10", "Été", "Suite 2", "Night", "E\u{301}té"]
            let rows = range.map { n in
                var row = item(n)
                row["title"] = names[n % names.count]
                row["album"] = "Album \(n % 3)"
                if n == 19 || n == 47 {
                    row["mime"] = mp3["mime"]
                    row["audio"] = mp3["audio"]
                }
                return row
            }
            return try makePage(rows, next: range.upperBound)
        }
        let a = try titles(1...32), b = try titles(33...64)
        let ordered = try ListenerCatalog(channel: CatalogScript(handshake + [a, b, a]))
        let firstBatch = try ordered.load(.search(""))
        let secondBatch = try ordered.load(.next(firstBatch))
        let refreshedBatch = try ordered.revisit(firstBatch, from: secondBatch)
        let both = [firstBatch, secondBatch]
        let visit = UUID()
        var results = GalleryResults()
        func check(_ pages: [ListenerPage], _ layout: GalleryLayout, sorted: Bool = true,
                   playable: Bool = false, source: UUID) {
            results.update(pages, source: source, layout: layout, sorted: sorted, playableOnly: playable)
            var expected = pages.flatMap(\.rows).filter { !playable || $0.playable }.map(GalleryTrack.init)
            if sorted { expected.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
            precondition(results.source == source)
            precondition(results.tracks.map(\.id) == expected.map(\.id))
            let groups = layout == .tracks || layout == .playlists ? [] :
                GalleryGroup.collect(expected, byArtist: layout == .artists, adjacent: layout == .feed)
            precondition(results.groups.map(\.key) == groups.map(\.key))
            precondition(results.groups.map { $0.tracks.map(\.id) } == groups.map { $0.tracks.map(\.id) })
        }
        for layout in GalleryLayout.allCases {
            check([firstBatch], layout, source: visit)
            check(both, layout, source: visit)
        }
        check(both, .feed, playable: true, source: visit)
        check(both, .albums, sorted: false, playable: true, source: visit)
        check(both, .matrix, source: visit)
        // A sleeve remains selected across a revalidated batch. Playback
        // must use the new row, never the old display identity or another visit.
        let firstRow = firstBatch.rows[0]
        guard let key = results.groups.first(where: { group in
            group.tracks.contains { $0.id == firstRow.id }
        })?.key else { preconditionFailure("Missing sleeve") }
        precondition(results.detail(key, source: visit)?.tracks.contains { $0.id == firstRow.id } == true)
        precondition(results.detail(key, source: UUID()) == nil)
        precondition(results.detail(nil, source: visit) == nil)
        let trail = GalleryTrail(visit: visit, layout: .matrix, destination: .group(key))
        var book = VisitPlaylists()
        func valid(_ hint: GalleryTrail, _ view: GalleryLayout) -> Bool {
            hint.matches(visit, layout: view, results: results, book: book)
        }
        precondition(valid(trail, .matrix) && !valid(trail, .albums))
        precondition(!valid(GalleryTrail(visit: UUID(), layout: .matrix, destination: .group(key)), .matrix))
        check([refreshedBatch, secondBatch], .matrix, source: visit)
        precondition(valid(trail, .matrix))
        let freshRows = results.detail(key, source: visit)?.tracks.map(\.id) ?? []
        precondition(!freshRows.contains(firstRow.id) && freshRows.contains(refreshedBatch.rows[0].id))
        check(both, .playlists, source: visit)
        precondition(!valid(trail, .matrix))
        book.update(secondBatch, connected: true)
        let list = VisitPlaylists.Playlist(name: "Repeat")
        book.save(list)
        let repeatTrack = GalleryTrack(secondBatch.rows[0])
        let first = book.add(repeatTrack, to: list.id)
        let duplicate = book.add(repeatTrack, to: list.id)
        precondition(first != nil && duplicate != nil && duplicate != first)
        book.playing = duplicate
        let saved = GalleryTrail(visit: visit, layout: .playlists, destination: .playlist(list.id))
        precondition(valid(saved, .playlists) && book.playing == duplicate && book.position?.index == 2)
        book.remove(list.id)
        precondition(!valid(saved, .playlists))
        check([], .tracks, source: UUID())
        precondition(!valid(trail, .matrix))
        precondition(results.detail(key, source: visit) == nil)
        print("PASS player drag direction, reversal, visit-scoped return and duplicate playlist position")
        precondition(results.tracks.isEmpty && results.groups.isEmpty)
        check(both, .artists, source: UUID())
        print("PASS incremental shelf order, title ties, filters and refreshed row identities")

        var index = GalleryIndex()
        func find(_ text: String, regex: Bool = false) -> GalleryHits {
            let input = GalleryQuery(visit: visit, revision: results.revision, text: text, regex: regex)
            let hits = index.find(input, in: results.tracks)!
            precondition(hits.query == input)
            return hits
        }
        check(both, .albums, source: visit)
        // Replacing an accent with its decomposed form must start a new
        // lookup, even when Swift considers the display strings equal.
        for pattern in [false, true] {
            let composed = find("été", regex: pattern)
            let decomposed = find("e\u{301}te\u{301}", regex: pattern)
            precondition(composed.query.text == decomposed.query.text)
            precondition(composed.query != decomposed.query)
            precondition(!results.canShow(composed.query, for: decomposed.query))
            precondition(results.canShow(decomposed.query, for: decomposed.query))
            precondition(!composed.rows.isEmpty && composed.rows.map(\.id) == decomposed.rows.map(\.id))
        }
        let withinLimit = find(String(repeating: "é", count: 129))
        let overLimit = find(String(repeating: "e\u{301}", count: 129))
        precondition(withinLimit.query != overLimit.query &&
                     withinLimit.problem == nil && overLimit.problem != nil)
        let literal = find("ete")
        precondition(!literal.rows.isEmpty && literal.suggestions.count <= 4)
        precondition(literal.rows.map(\.id) == results.tracks.filter {
            $0.title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) == "ete"
        }.map(\.id))
        precondition(find("^é.t", regex: true).rows.isEmpty)
        precondition(find("^(ÉTÉ|suite [0-9]+)$", regex: true).rows.count ==
            results.tracks.filter { $0.title != "Night" }.count)
        precondition(find("Suite [").rows.isEmpty && find("Suite [").problem == nil)
        precondition(find("Suite [", regex: true).problem != nil)
        precondition(find(#"\D"#, regex: true).problem != nil)
        precondition(find(String(repeating: "a", count: 257)).problem != nil)
        precondition(find("album 1").rows.contains { !$0.playable })
        precondition(find("album 1").suggestions.allSatisfy { $0 != "Album 1" })
        precondition(find("sui").suggestions.contains("Suite 2"))
        precondition(results.current(both) && !results.current([refreshedBatch, secondBatch]))
        // Identical selections may share rows, but each spelling must
        // keep its own completions and pattern mode.
        let completion = find("Suite 2")
        let precise = find("^Suite 2$", regex: true)
        precondition(!precise.rows.isEmpty && precise.suggestions.contains("Suite 2"))
        precondition(!completion.suggestions.contains("Suite 2"))
        precondition(find("Suite 2").suggestions == completion.suggestions)
        precondition(find("^Suite 2$", regex: true).suggestions == precise.suggestions)
        for i in 0..<40 { _ = find("No result \(i)") }
        precondition(find("Suite 2").rows.map(\.id) == completion.rows.map(\.id))
        let priorHits = find("suite")
        let refined = find("suite 2")
        precondition(results.canRetain(priorHits.query, for: refined.query))
        precondition(!results.canShow(priorHits.query, for: refined.query))
        // Tapping a suggestion can change capitalization as well as length.
        let partial = find("sui")
        let choice = find("Suite 2")
        precondition(results.canRetain(partial.query, for: choice.query, options: partial.suggestions))
        precondition(!results.canShow(partial.query, for: choice.query))
        precondition(!results.canRetain(priorHits.query, for: find("song").query))
        precondition(!results.canRetain(priorHits.query, for: find("suite", regex: true).query))
        let nextVisit = GalleryQuery(visit: UUID(), revision: results.revision, text: "suite", regex: false)
        precondition(!results.canRetain(priorHits.query, for: nextVisit))
        let freshVisit = index.find(nextVisit, in: [])
        precondition(freshVisit?.rows.isEmpty == true && freshVisit?.suggestions.isEmpty == true)
        precondition(find("suite").rows.map(\.id) == priorHits.rows.map(\.id))
        // Keep the result list stable only after a verified revisit. A new
        // visit, edit or collection must discard the previous row identities.
        let renewed: GalleryTrack
        do {
            let checked = [refreshedBatch, secondBatch]
            func rebound(_ pages: [ListenerPage], request: GalleryQuery? = nil) -> GalleryHits? {
                results.rechecked(priorHits, in: pages, for: request ?? priorHits.query,
                                  sorted: true, playableOnly: false)
            }
            let replacement = rebound(checked)!
            let oldIDs = Set(firstBatch.rows.map(\.id))
            precondition(replacement.rows.map(\.order) == priorHits.rows.map(\.order))
            precondition(!replacement.rows.contains { oldIDs.contains($0.id) })
            precondition(replacement.suggestions == priorHits.suggestions)
            renewed = replacement.rows.first { $0.id == refreshedBatch.rows[0].id }!
            var mixed = priorHits
            let first = mixed.rows.firstIndex { $0.id == firstBatch.rows[0].id }!
            mixed.rows[first] = renewed
            precondition(results.rechecked(mixed, in: checked, for: priorHits.query,
                                          sorted: true, playableOnly: false) == nil)
            precondition(rebound([]) == nil && rebound(both) == nil)
            precondition(rebound(checked.reversed()) == nil)
            precondition(rebound(checked, request: nextVisit) == nil)
            precondition(rebound(checked, request: refined.query) == nil)
            precondition(rebound(checked, request: find("suite", regex: true).query) == nil)
            let late = GalleryQuery(visit: visit, revision: UUID(), text: "suite", regex: false)
            precondition(rebound(checked, request: late) == nil)
            precondition(rebound([refreshedBatch, firstBatch]) == nil)
            precondition(results.rechecked(priorHits, in: checked, for: priorHits.query,
                                          sorted: true, playableOnly: true) == nil)
            precondition(results.rechecked(priorHits, in: checked, for: priorHits.query,
                                          sorted: false, playableOnly: false) == nil)
            let plain = priorHits.switched(from: priorHits.query)!
            let pattern = find("suite", regex: true)
            precondition(plain.query == pattern.query && plain.rows.map(\.id) == pattern.rows.map(\.id))
            precondition(plain.suggestions == pattern.suggestions)
            precondition(priorHits.switched(from: nextVisit) == nil && priorHits.switched(from: late) == nil)
            for text in ["^suite$", "s.*", "s+", "[", "#", "é", "", String(repeating: "a", count: 129)] {
                let rejected = find(text)
                precondition(rejected.switched(from: rejected.query) == nil)
            }
            print("PASS renewed row identities, withdrawn results and equivalent search modes")
        }
        check([refreshedBatch, secondBatch], .albums, source: visit)
        let new = find("suite")
        precondition(!results.canRetain(priorHits.query, for: new.query))
        precondition(priorHits.query != new.query && priorHits.rows.map(\.id) != new.rows.map(\.id))
        precondition(!new.rows.contains { $0.id == firstRow.id })
        check(both, .tracks, playable: true, source: visit)
        precondition(find("album").rows.allSatisfy(\.playable))
        check([firstBatch], .albums, sorted: false, source: visit)
        var viewport = GalleryViewport()
        let pair = Array(results.tracks.prefix(2))
        precondition(pair.count == 2)
        let previous = pair[0], next = pair[1]
        let clipped = CGRect(x: 0, y: 24, width: 402, height: 660)
        let whole = CGRect(x: 0, y: -42, width: 402, height: 660)
        viewport.update(previous.id, visible: GalleryViewport.contains(66, in: clipped))
        viewport.update(next.id, visible: GalleryViewport.contains(66, in: whole))
        precondition(viewport.first(in: pair, fallback: previous.order) == next.order)
        precondition(!GalleryViewport.contains(66, in: nil))
        precondition(!GalleryViewport.contains(66, in: CGRect(x: 0, y: -610, width: 402, height: 660)))
        viewport.update(previous.id, visible: true)
        precondition(viewport.first(in: pair.reversed(), fallback: nil) == next.order)
        precondition(viewport.first(in: pair, fallback: nil) == previous.order)
        viewport.update(previous.id, visible: false)
        viewport.replace(next.id, with: previous.id)
        precondition(viewport.first(in: pair.reversed(), fallback: nil) == previous.order)
        viewport.replace(next.id, with: UUID())
        viewport.update(previous.id, visible: false)
        precondition(viewport.first(in: pair, fallback: nil) == nil)
        precondition(viewport.first(in: pair, fallback: previous.order) == previous.order)
        let firstHits = find("suite")
        precondition(!results.current(both) && results.current(both, includingAppend: true))
        precondition(!results.current([refreshedBatch, secondBatch], includingAppend: true))
        check(both, .albums, sorted: false, source: visit)
        let appended = find("suite")
        precondition(results.canShow(firstHits.query, for: appended.query))
        precondition(results.canSendWords(firstHits.query, for: appended.query))
        precondition(!results.canSendWords(firstHits.query, for: find("suites").query))
        precondition(!results.canSendWords(firstHits.query, for: find("suite", regex: true).query))
        precondition(!results.canSendWords(nextVisit, for: appended.query))
        precondition(!results.canShow(firstHits.query, for: find("other").query))
        precondition(!results.canShow(firstHits.query, for: find("suite", regex: true).query))
        precondition(!results.canShow(nextVisit, for: appended.query))
        check([refreshedBatch, secondBatch], .albums, sorted: false, source: visit)
        precondition(!results.canShow(appended.query, for: find("suite").query))
        check([firstBatch], .albums, source: visit)
        let sortedHits = find("suite")
        check(both, .albums, source: visit)
        precondition(!results.canShow(sortedHits.query, for: find("suite").query))
        precondition(results.canRetain(sortedHits.query, for: find("suite").query))
        precondition(results.canSendWords(sortedHits.query, for: find("suite").query))
        precondition(!results.canSendWords(sortedHits.query, for: find("suites").query))
        let word = find("é").query
        precondition(results.canSendWords(word, for: word))
        precondition(!results.canSendWords(word, for: find("e\u{301}").query))
        precondition(!results.canRetain(sortedHits.query, for: find("suites").query))
        precondition(!results.canRetain(sortedHits.query, for: find("suite", regex: true).query))
        check([refreshedBatch, secondBatch], .albums, source: visit)
        precondition(!results.canRetain(sortedHits.query, for: find("suite").query))
        precondition(!results.canSendWords(sortedHits.query, for: find("suite").query))
        print("PASS live literal, expressions, options, playable filter and replaced visit rows")

        let display = ShelfDisplay()
        let blue = GalleryTrack(firstBatch.rows[0])
        let amber = GalleryTrack(firstBatch.rows[1])
        do {
            let request = GalleryQuery(visit: visit, revision: UUID(), text: ".*", regex: true)
            let choices = [blue.title, amber.title, "Iris & Co.", "Album 1"]
            var hits = GalleryHits(query: request, rows: [blue, amber], suggestions: choices)
            precondition(hits.completions == ["Iris & Co.", "Album 1"])
            precondition(hits.suggestions == choices)
            hits.rows = firstBatch.rows.prefix(5).map(GalleryTrack.init)
            precondition(hits.completions == choices)
            precondition(blue.playbackIssue == nil)
            let unsupported = GalleryTrack(firstBatch.rows[18])
            precondition(!unsupported.playable && unsupported.playbackIssue == "MPEG audio isn’t supported.")
            print("PASS short result titles, complete suggestions and listener-facing format reason")
        }
        let exact = [blue.id, amber.id]
        let expiry = ContinuousClock.now + .seconds(60)
        let pixels = Data([255, 0, 0])
        let picture: Fields = ["width": 1, "height": 1, "bytes": 3, "format": "rgb8-srgb",
                               "origin": "external", "revision": "7fa54a42524916a1648ec76ce75d295024840b7a3a4f4bbaf3e43155d0014767"]
        var metadata: Fields = ["schema": 1, "source": "embedded", "art": picture, "credits": [
            ["role": "artist", "position": 1, "label": "Iris & Co.", "source": "embedded"],
            ["role": "artist", "position": 2, "label": "Sana", "source": "embedded"]],
            "edition": "Live", "track": item(1)["id"]!, "version": wav["version"]!]
        let doc = try JSONSerialization.data(withJSONObject: metadata)
        func beginDisplayVisit() -> UUID {
            display.begin(source: visit, page: firstBatch, approved: exact, until: expiry)!
        }
        let allTags: Fields = ["title": "Original song", "album": "Original album",
            "edition": "Live", "releaseVersion": "Stereo", "date": "2020-11-05",
            "originalDate": "1999-09-09", "year": "2021", "discNumber": "02/04", "trackNumber": "07/13"]
        let tagged = try JSONSerialization.data(withJSONObject: metadata.merging(allTags) { _, new in new })
        let tagVisit = beginDisplayVisit()
        precondition(display.present(tagVisit, row: blue.id) { (tagged, pixels) })
        let complete = display.entry(for: blue, source: visit)!
        precondition(complete.release == ["Live", "Stereo", "2020-11-05", "2021", "1999-09-09"])
        precondition(complete.originals(for: blue) == ["Title · Original song", "Album · Original album",
                                                     "Disc 02/04", "Track 07/13"])
        let fullFields = ShelfDisplay.Fields(catalogNumber: true, medium: true)
        let oneField = ShelfDisplay.Fields(catalogNumber: false, medium: true)
        func extraVisit(_ fields: ShelfDisplay.Fields) -> UUID {
            display.begin(source: visit, page: firstBatch, approved: exact,
                          permissions: [blue.id: fields], until: expiry)!
        }
        func extra(_ id: UUID, _ catalog: String?, _ media: String?,
                   row: UUID? = nil, track: String? = nil, version: String? = nil) -> ShelfDisplay.Originals {
            .init(visit: id, row: row ?? blue.id, track: track ?? (item(1)["id"] as! String),
                  version: version ?? (wav["version"] as! String), catalogNumber: catalog, medium: media)
        }
        let supplement = extraVisit(fullFields)
        let request = extra(supplement, "CT-001", "Vinyl")
        precondition(display.present(supplement, row: blue.id, originals: request) { (tagged, pixels) })
        let credit = display.entry(for: blue, source: visit)!
        precondition(credit.originals(for: blue) == complete.originals(for: blue) +
                     ["Catalog · CT-001", "Medium · Vinyl"])
        precondition(credit.release == complete.release && credit.image != nil)
        // A missing response differs from an explicit answer with absent tags.
        precondition(!display.present(supplement, row: blue.id) { (tagged, pixels) })
        precondition(display.entry(for: blue, source: visit) == nil)
        let narrowed = extraVisit(oneField)
        let mediaOnly = extra(narrowed, nil, "Shellac")
        precondition(display.present(narrowed, row: blue.id, originals: mediaOnly) { (doc, pixels) })
        precondition(display.entry(for: blue, source: visit)?.originals(for: blue) == ["Medium · Shellac"])
        let wrongField = extra(narrowed, "CT-002", nil)
        precondition(!display.present(narrowed, row: blue.id, originals: wrongField) { (tagged, pixels) })
        precondition(display.entry(for: blue, source: visit) == nil)
        let regular = beginDisplayVisit()
        let noGrant = extra(regular, "CT-002", "CD")
        precondition(!display.present(regular, row: blue.id, originals: noGrant) { (tagged, pixels) })
        let onlyCatalog = extraVisit(.init(catalogNumber: true, medium: false))
        let number = extra(onlyCatalog, "001-02", nil)
        precondition(display.present(onlyCatalog, row: blue.id, originals: number) { (doc, pixels) })
        precondition(display.entry(for: blue, source: visit)?.originals(for: blue) == ["Catalog · 001-02"])
        let wrongMedium = extra(onlyCatalog, nil, "Vinyl")
        precondition(!display.present(onlyCatalog, row: blue.id, originals: wrongMedium) { (doc, pixels) })
        precondition(display.entry(for: blue, source: visit) == nil)
        for defect in 0..<9 {
            let token = extraVisit(fullFields)
            let missing = extra(token, nil, nil)
            precondition(display.present(token, row: blue.id, originals: missing) { (doc, pixels) })
            precondition(display.entry(for: blue, source: visit)?.originals(for: blue) == [])
            let bad = [request, extra(token, "CT-001", nil, row: amber.id),
                       extra(token, nil, "CD", track: item(2)["id"] as? String),
                       extra(token, "CT-001", "CD", version: String(repeating: "0", count: 64)),
                       extra(token, "abc\nxyz", "CD"), extra(token, "CT", "  "),
                       extra(token, nil, String(repeating: "a", count: 121)),
                       extra(token, "A\u{202e}B", nil),
                       extra(token, String(repeating: "💿", count: 121), nil)][defect]
            precondition(!display.present(token, row: blue.id, originals: bad) { (tagged, pixels) })
            precondition(display.entry(for: blue, source: visit) == nil)
        }
        precondition(display.begin(source: visit, page: firstBatch, approved: [blue.id],
                                   permissions: [amber.id: fullFields], until: expiry) == nil)
        let neither = ShelfDisplay.Fields(catalogNumber: false, medium: false)
        precondition(display.begin(source: visit, page: firstBatch, approved: [blue.id],
                                   permissions: [blue.id: neither], until: expiry) == nil)
        print("PASS separate catalog and medium, omission, narrowing and changed identity")
        for field in allTags.keys {
            var invalid = metadata.merging(allTags) { _, new in new }
            invalid[field] = "hidden\nline"
            let bytes = try JSONSerialization.data(withJSONObject: invalid)
            let next = beginDisplayVisit()
            precondition(display.present(next, row: blue.id) { (tagged, pixels) })
            precondition(!display.present(next, row: blue.id) { (bytes, pixels) })
            precondition(display.entry(for: blue, source: visit) == nil)
        }
        // Only an independently authorized release grouping may choose
        // another row's pixels. The recording never inherits a cover.
        let fourth = GalleryTrack(firstBatch.rows[3])
        let albumRows = [blue, fourth]
        var fourthFields = metadata
        fourthFields["track"] = item(4)["id"]!
        let fourthBytes = try JSONSerialization.data(withJSONObject: fourthFields)
        var firstFields = metadata
        firstFields["art"] = NSNull()
        let withoutPicture = try JSONSerialization.data(withJSONObject: firstFields)
        let group = ShelfDisplay.Album(members: 3, representative: 1)
        func grouped(_ albums: [ShelfDisplay.Album]) -> UUID? {
            display.begin(source: visit, page: firstBatch, approved: albumRows.map(\.id),
                          albums: albums, until: expiry)
        }
        // A 22-track edition spans two pages. The server nominates the
        // only admitted slot, while the UI independently sorts the songs.
        typealias Member = ShelfDisplay.Edition.Member
        let members: [Member] = both.flatMap { batch in
            batch.rows.filter { $0.album == firstBatch.rows[0].album }.map { row in
                Member(track: item(Int(row.displayOrder))["id"] as! String,
                       version: wav["version"] as! String, page: batch, row: row.id)
            }
        }
        let editionRows = both.flatMap(\.rows).filter { $0.album == blue.album }.map(GalleryTrack.init)
        precondition(members.count == 22 && editionRows.count == members.count)
        func largeEdition(_ members: [Member], _ slot: Int = 0) -> UUID? {
            display.begin(source: visit, page: firstBatch, approved: [blue.id],
                          editions: [.init(members: members, representative: slot)], until: expiry)
        }
        let large = largeEdition(members)!
        precondition(display.present(large, row: blue.id) { (doc, pixels) })
        precondition(display.albumCover(for: editionRows.reversed(), source: visit)?.image.width == 1)
        precondition(display.albumCover(for: Array(editionRows.dropLast()), source: visit) == nil)
        precondition(display.albumCover(for: editionRows + [amber], source: visit) == nil)
        precondition(display.albumCover(for: editionRows, source: UUID()) == nil)
        precondition(display.entry(for: fourth, source: visit) == nil)
        display.update(source: visit, pages: [firstBatch])
        precondition(display.albumCover(for: editionRows, source: visit) == nil)
        precondition(display.entry(for: blue, source: visit) == nil)
        precondition(largeEdition(Array(members.prefix(16))) == nil)
        precondition(largeEdition(members + [members[1]]) == nil)
        precondition(largeEdition(members, 1) == nil)
        precondition(largeEdition(Array(members.dropFirst())) == nil)
        let earlierMember = members[1]
        var wrong = members
        wrong[1] = Member(track: earlierMember.track, version: String(repeating: "0", count: 64),
                          page: earlierMember.page, row: earlierMember.row)
        precondition(largeEdition(wrong) == nil)
        wrong[1] = Member(track: earlierMember.track, version: earlierMember.version,
                          page: secondBatch, row: earlierMember.row)
        precondition(largeEdition(wrong) == nil)
        wrong[1] = Member(track: members[0].track, version: members[0].version,
                          page: refreshedBatch, row: refreshedBatch.rows[0].id)
        precondition(largeEdition(wrong) == nil)
        let ordinary = grouped([])!
        precondition(display.present(ordinary, row: fourth.id) { (fourthBytes, pixels) })
        precondition(display.present(ordinary, row: blue.id) { (withoutPicture, Data()) })
        precondition(display.albumCover(for: albumRows, source: visit) == nil)
        let allowed = grouped([group])!
        precondition(display.present(allowed, row: fourth.id) { (fourthBytes, pixels) })
        precondition(display.albumCover(for: albumRows, source: visit) == nil)
        precondition(display.present(allowed, row: blue.id) { (withoutPicture, Data()) })
        precondition(display.albumCover(for: albumRows.reversed(), source: visit)?.image.width == 1)
        precondition(display.entry(for: blue, source: visit)?.image == nil)
        precondition(display.albumCover(for: [fourth], source: visit) == nil)
        precondition(display.albumCover(for: [fourth, blue, blue], source: visit) == nil)
        precondition(display.albumCover(for: [blue, amber], source: visit) == nil)
        precondition(display.albumCover(for: albumRows, source: UUID()) == nil)
        var alternative = picture
        alternative["revision"] = "ae974d4a74c2371d8cfe842b7aa4f6698de8570526eeb3db1941b0b72311d470"
        var alternativeFields = metadata
        alternativeFields["art"] = alternative
        let distinct = try JSONSerialization.data(withJSONObject: alternativeFields)
        precondition(display.present(allowed, row: blue.id) { (distinct, Data([0, 0, 255])) })
        precondition(display.albumCover(for: albumRows, source: visit) == nil)
        precondition(display.entry(for: blue, source: visit)?.image?.width == 1)
        precondition(grouped([group, group]) == nil)
        precondition(display.albumCover(for: albumRows, source: visit) == nil)
        for invalid in [ShelfDisplay.Album(members: 0, representative: 0), .init(members: 1, representative: 1),
                        .init(members: 5, representative: 0), .init(members: 1, representative: -1),
                        .init(members: 3, representative: 2)] {
            precondition(grouped([invalid]) == nil)
        }
        func checkEditionCovers() throws {
            // Two complete editions share their displayed album and artist.
            // Approval slots deliberately differ from the on-screen order.
            let twinRows = [0, 3, 6, 9].map { GalleryTrack(firstBatch.rows[$0]) }
            let twins = GalleryGroup.collect(twinRows)
            precondition(twins.count == 1)
            let positions = [2, 0, 3, 1]
            let two = [ShelfDisplay.Album(members: 5, representative: 2),
                       ShelfDisplay.Album(members: 10, representative: 3)]
            func approve(_ groups: [ShelfDisplay.Album]) -> UUID {
                display.begin(source: visit, page: firstBatch,
                              approved: positions.map { twinRows[$0].id }, albums: groups, until: expiry)!
            }
            func submit(_ token: UUID, _ index: Int, _ source: Fields, _ rgb: Data) throws {
                var copy = source
                copy["track"] = item(index * 3 + 1)["id"]!
                let bytes = try JSONSerialization.data(withJSONObject: copy)
                precondition(display.present(token, row: twinRows[index].id) { (bytes, rgb) })
            }
            let pair = approve(two)
            try submit(pair, 1, metadata, pixels)
            try submit(pair, 0, firstFields, Data())
            try submit(pair, 2, firstFields, Data())
            precondition(display.editionCovers(for: twinRows, source: visit).isEmpty)
            let azure = Data([0, 0, 255])
            try submit(pair, 3, alternativeFields, azure)
            func shownCovers(_ rows: [GalleryTrack]) -> [Data] {
                display.editionCovers(for: rows, source: visit).map { $0.image.dataProvider!.data! as Data }
            }
            precondition(display.albumCover(for: twinRows, source: visit) == nil)
            precondition(shownCovers(twins[0].tracks) == [pixels, azure])
            precondition(shownCovers(twinRows.reversed()) == [azure, pixels])
            precondition(shownCovers([twinRows[2], blue, twinRows[3], fourth]) == [azure, pixels])
            precondition(shownCovers([blue, fourth]) == [pixels])
            precondition(display.entry(for: blue, source: visit)?.image == nil)
            precondition(display.editionCovers(for: twinRows, source: UUID()).isEmpty)
            precondition(shownCovers(twinRows + [fourth]).isEmpty)
            precondition(shownCovers(Array(twinRows.dropFirst())).isEmpty)
            precondition(shownCovers(twinRows + [amber]).isEmpty)
            try submit(pair, 2, metadata, pixels)
            precondition(shownCovers(twinRows).isEmpty)
            let partial = approve([two[1]])
            for i in twinRows.indices { try submit(partial, i, metadata, pixels) }
            precondition(shownCovers(twinRows).isEmpty)
            let singles = approve(positions.indices.map {
                ShelfDisplay.Album(members: 1 << $0, representative: $0)
            })
            for i in twinRows.indices { try submit(singles, i, metadata, pixels) }
            precondition(shownCovers(twinRows) == [pixels, pixels, pixels, pixels])
            display.update(source: visit, pages: [])
            precondition(shownCovers(twinRows).isEmpty)
            precondition(!display.present(singles, row: blue.id) { (doc, pixels) })
        }
        try checkEditionCovers()
        let old = beginDisplayVisit()
        precondition(display.present(old, row: blue.id) { (doc, pixels) })
        let shown = display.entry(for: blue, source: visit)
        precondition(shown?.image?.width == 1 && shown?.external == true)
        precondition(shown?.credits.map(\.label) == ["Iris & Co.", "Sana"] && shown?.release == ["Live"])
        precondition(display.entry(for: blue, source: UUID()) == nil)
        precondition(display.entry(for: GalleryTrack(refreshedBatch.rows[0]), source: visit) == nil)
        precondition(!display.present(old, row: amber.id) { (doc, pixels) })
        precondition(display.entry(for: blue, source: visit) == nil)
        for broken in [Data(), Data([255, 0]), Data([255, 1, 0])] {
            let token = beginDisplayVisit()
            precondition(display.present(token, row: blue.id) { (doc, pixels) })
            precondition(!display.present(token, row: blue.id) { (doc, broken) })
            precondition(display.entry(for: blue, source: visit) == nil)
        }
        let invalidCredit: Fields = ["role": "performer", "label": "A", "position": 2, "source": "embedded"]
        let substitutions: [Fields] = [
            ["source": "unknown"], ["version": String(repeating: "0", count: 64)],
            ["credits": [invalidCredit]], ["edition": "Disc\nTwo"],
            ["art": picture.merging(["width": 129]) { _, new in new }]
        ]
        for changes in substitutions {
            let invalid = try JSONSerialization.data(withJSONObject: metadata.merging(changes) { _, new in new })
            let current = beginDisplayVisit()
            precondition(display.present(current, row: blue.id) { (doc, pixels) })
            precondition(!display.present(current, row: blue.id) { (invalid, pixels) })
            precondition(display.entry(for: blue, source: visit) == nil)
        }
        let detached = beginDisplayVisit()
        precondition(display.present(detached, row: blue.id) { (doc, pixels) })
        display.update(source: UUID(), pages: [firstBatch])
        precondition(display.entry(for: blue, source: visit) == nil)
        precondition(!display.present(detached, row: blue.id) { preconditionFailure() })
        let superseded = beginDisplayVisit()
        precondition(!display.present(superseded, row: blue.id) {
            let newer = beginDisplayVisit()
            precondition(display.present(newer, row: blue.id) { (doc, pixels) })
            return nil
        })
        precondition(display.entry(for: blue, source: visit) != nil)
        let replacement = beginDisplayVisit()
        precondition(!display.present(old, row: blue.id) { preconditionFailure() })
        precondition(display.present(replacement, row: blue.id) { (doc, pixels) })
        display.update(source: visit, pages: [firstBatch, secondBatch])
        precondition(display.entry(for: blue, source: visit) != nil)
        // A newly checked row cannot acquire the old row's cover or source
        // labels even between a refresh and the display withdrawal callback.
        precondition(display.present(replacement, row: blue.id) { (tagged, pixels) })
        precondition(display.entry(for: blue, source: visit)?.title == "Original song")
        precondition(display.entry(for: blue, source: visit)?.image != nil)
        precondition(renewed.key == blue.key && renewed.id != blue.id)
        precondition(display.entry(for: renewed, source: visit) == nil)
        display.update(source: visit, pages: [refreshedBatch])
        precondition(display.entry(for: blue, source: visit) == nil)
        precondition(display.entry(for: renewed, source: visit) == nil)
        precondition(!display.present(replacement, row: blue.id) { preconditionFailure() })
        precondition(!display.present(replacement, row: renewed.id) { preconditionFailure() })
        let single = display.begin(source: visit, page: firstBatch, approved: [blue.id], until: expiry)!
        precondition(display.present(single, row: blue.id) { (doc, pixels) })
        precondition(!display.present(old, row: amber.id) { preconditionFailure() })
        precondition(display.entry(for: blue, source: visit) != nil)
        precondition(!display.present(single, row: amber.id) { preconditionFailure() })
        let retiredAfterMismatch = display.entry(for: blue, source: visit)
        precondition(retiredAfterMismatch == nil)
        let cancelled = beginDisplayVisit()
        precondition(!display.present(cancelled, row: blue.id) {
            display.withdraw()
            return (doc, pixels)
        })
        precondition(display.begin(source: visit, page: firstBatch, approved: exact, until: .now) == nil)
        precondition(display.begin(source: visit, page: firstBatch, approved: exact, until: .now + .seconds(310)) == nil)
        precondition(display.begin(source: visit, page: secondBatch, approved: exact, until: expiry) == nil)
        precondition(display.begin(source: visit, page: firstBatch, approved: [blue.id, blue.id], until: expiry) == nil)
        metadata.removeValue(forKey: "art")
        let noArt = try JSONSerialization.data(withJSONObject: metadata)
        let bare = beginDisplayVisit()
        precondition(display.present(bare, row: blue.id) { (noArt, Data()) })
        precondition(display.entry(for: blue, source: visit)?.image == nil)
        precondition(display.entry(for: blue, source: visit)?.credits.count == 2)
        precondition(display.present(bare, row: blue.id) { (tagged, pixels) })
        var repeatedLabels = metadata
        repeatedLabels["title"] = blue.title
        repeatedLabels["album"] = blue.album.isEmpty ? nil : blue.album
        let repeatedLabelsDocument = try JSONSerialization.data(withJSONObject: repeatedLabels)
        precondition(display.present(bare, row: blue.id) { (repeatedLabelsDocument, Data()) })
        precondition(display.entry(for: blue, source: visit)?.originals(for: blue) == [])
        precondition(!display.present(bare, row: blue.id) { nil })
        precondition(display.entry(for: blue, source: visit) == nil)
        print("PASS exact display rows, admission, retirement and no-art credits")

        // A repeated name can be any of the three fields. Exercise triple
        // packing across blocks, trailing padding and a later replacement.
        let label = String(repeating: "x", count: 240)
        let packed = try (0..<16).map { batch in
            let items: [Fields] = (1...32).map { i in
                let n = batch * 32 + i
                var entry = item(n)
                entry["title"] = label + String(n)
                entry["artist"] = n % 2 == 0 ? "Silver" : "Amber"
                entry["album"] = n % 3 == 0 ? "Amber" : ""
                return entry
            }
            return try makePage(items, next: (batch + 1) * 32)
        }
        let names = try ListenerCatalog(channel: CatalogScript(handshake + packed))
        var labelPage = try names.load(.search(""))
        var many = labelPage.rows.map(GalleryTrack.init)
        for _ in 1..<16 {
            labelPage = try names.load(.next(labelPage))
            many.append(contentsOf: labelPage.rows.map(GalleryTrack.init))
        }
        let snapshot = UUID()
        for (text, regex) in [("^amber$", true), ("sil", false), ("x512$", true), ("^$", true)] {
            let q = GalleryQuery(visit: visit, revision: snapshot, text: text, regex: regex)
            let found = index.find(q, in: many)!
            let expected = many.filter { row in
                [row.title, row.artist, row.album].contains { name in
                    let options: String.CompareOptions = regex ? [.caseInsensitive, .regularExpression] : [.caseInsensitive]
                    return name.isEmpty ? text == "^$" : name.range(of: text, options: options) != nil
                }
            }
            precondition(found.rows.map(\.id) == expected.map(\.id) && !expected.isEmpty)
            if text == "sil" { precondition(found.suggestions == ["Silver"]) }
        }
        let none = GalleryQuery(visit: visit, revision: UUID(), text: "[", regex: true)
        precondition(index.find(none, in: [])?.problem != nil)
        print("PASS repeated folded labels across multiple search blocks")

        // Cross the row limit with unique labels that still fit in 96 KiB.
        let shortPages = try (0..<67).map { batch in
            let items: [Fields] = (1...32).map { offset in
                let n = batch * 32 + offset
                var row = item(n)
                row["title"] = "T\(n)"
                row["artist"] = "A\(n)"
                row["album"] = "B\(n)"
                return row
            }
            return try makePage(items, next: (batch + 1) * 32)
        }
        let shortCatalog = try ListenerCatalog(channel: CatalogScript(handshake + shortPages))
        var shortPage = try shortCatalog.load(.search(""))
        var shortRows = shortPage.rows.map(GalleryTrack.init)
        for _ in 1..<67 {
            shortPage = try shortCatalog.load(.next(shortPage))
            shortRows.append(contentsOf: shortPage.rows.map(GalleryTrack.init))
        }
        let shortSnapshot = UUID()
        for (text, regex) in [("B2144", false), ("^a(2112|2113|2144)$", true)] {
            let input = GalleryQuery(visit: visit, revision: shortSnapshot, text: text, regex: regex)
            let tail = index.find(input, in: shortRows)!
            let orders: [UInt64] = regex ? [2112, 2113, 2144] : [2144]
            precondition(tail.problem == nil && tail.rows.map(\.order) == orders)
        }
        print("PASS short labels spanning the native search row limit")

        // The ending index must never admit a row on its own. Match each
        // field separately and preserve the first eligible suggestion even
        // when two different spellings fold to the same bytes.
        do {
            let batches = try (0..<16).map { batch in
                let values: [Fields] = (1...32).map { offset in
                    let n = batch * 32 + offset
                    var row = item(n)
                    let names = ["Café 1234", "Cafe 1234", "Night 5678"]
                    row["title"] = n % 10 < 3 ? names[n % 10] : "Other \(n)"
                    row["artist"] = n % 10 == 0 ? names[0] : "Artist \(n % 11)"
                    row["album"] = n % 10 == 2 ? "Album 1234" : "Shelf 5678"
                    return row
                }
                if batch == 15 { return try makePage(values) }
                return try makePage(values, next: (batch + 1) * 32)
            }
            let catalog = try ListenerCatalog(channel: CatalogScript(handshake + batches))
            var batch = try catalog.load(.search(""))
            var rows = batch.rows.map(GalleryTrack.init)
            while batch.hasNext {
                batch = try catalog.load(.next(batch))
                rows.append(contentsOf: batch.rows.map(GalleryTrack.init))
            }
            var snapshot = UUID()
            var source = visit
            func lookup(_ pattern: String) -> GalleryHits {
                let query = GalleryQuery(visit: source, revision: snapshot, text: pattern, regex: true)
                return index.find(query, in: rows)!
            }
            func compare(_ pattern: String) throws {
                let expression = try NSRegularExpression(pattern: pattern)
                var order = [UUID]()
                var suggestions = [String]()
                for row in rows {
                    var found = false
                    for name in [row.artist, row.album, row.title] {
                        let label = name.lowercased().replacingOccurrences(of: "é", with: "e")
                        let span = NSRange(label.startIndex..., in: label)
                        if expression.firstMatch(in: label, range: span) == nil { continue }
                        found = true
                        if suggestions.count < 4 && !suggestions.contains(name) { suggestions.append(name) }
                    }
                    if found { order.append(row.id) }
                }
                let hits = lookup(pattern)
                precondition(hits.problem == nil && hits.rows.map(\.id) == order)
                precondition(hits.suggestions == suggestions)
            }
            for pattern in ["^artist 10$", "artist 10$", "^cafe 1234$", "^(cafe|album) 1234$",
                            "1234$|1234$", "5678$", "1234$|5678$", "^artist 10$|1234$",
                            "^other|^artist 10$", "^artist 10$|^other", "^other [1-9]+$",
                            ".*\\s1234$", "8888$", "^night 5678$|^artist 10$"] {
                try compare(pattern)
            }
            for invalid in ["()8888$", "a||b1234$", "[abc1234$", String(repeating: "x", count: 129) + "8888$"] {
                precondition(lookup(invalid).problem != nil)
            }
            rows.reverse()
            snapshot = UUID()
            try compare("^artist 10$")
            try compare("artist 10$")
            rows.reverse()
            source = UUID()
            try compare("^artist 10$")
            try compare("artist 10$")
            print("PASS anchored search order, revisions, duplicate fields and suggestions")
        }

        do {
            // Every early row matches. No result cell or scroll event is
            // needed to drive the authorized cursor to the 2,029th row.
            let pages = try (0..<64).map { n in
                let end = min(2029, (n + 1) * 32)
                let rows = (n * 32 + 1...end).map { i in
                    var value = item(i)
                    value["title"] = "Side \(i)"
                    return value
                }
                if n == 63 { return try makePage(rows) }
                return try makePage(rows, next: end)
            }
            let channel = CatalogScript(handshake + pages)
            let session = try ListenerCatalog(channel: channel)
            var page = try session.load(.search(""))
            var last: GalleryContinuation?
            var orders = [UInt64]()
            var index = GalleryIndex()
            for n in 1...64 {
                let request = GalleryQuery(visit: visit, revision: UUID(), text: "^side ", regex: true)
                let rows = page.rows.map(GalleryTrack.init)
                let hits = index.find(request, in: rows)!
                orders.append(contentsOf: hits.rows.map(\.order))
                func step(_ value: GalleryHits?, _ displayed: UUID?) -> GalleryContinuation? {
                    GalleryContinuation(request, result: value, tail: page, displayed: displayed)
                }
                precondition(step(nil, page.id) == nil && step(hits, UUID()) == nil)
                for wrong in [
                    GalleryQuery(visit: UUID(), revision: request.revision, text: request.text, regex: true),
                    GalleryQuery(visit: visit, revision: UUID(), text: request.text, regex: true),
                    GalleryQuery(visit: visit, revision: request.revision, text: "^side 1", regex: true),
                    GalleryQuery(visit: visit, revision: request.revision, text: request.text, regex: false)
                ] {
                    precondition(step(GalleryHits(query: wrong), page.id) == nil)
                }
                var invalid = GalleryHits(query: request)
                invalid.problem = "Incomplete"
                precondition(step(invalid, page.id) == nil)
                if n == 64 {
                    precondition(step(hits, page.id) == nil)
                } else {
                    let next = step(hits, page.id)!
                    precondition(next.follows(last) == (n > 1))
                    last = next
                    page = try session.load(.next(page))
                }
            }
            precondition(orders == Array(1...UInt64(2029)))
            precondition(channel.requests.count == 66)
            for (i, request) in channel.requests.dropFirst(2).enumerated() {
                let body = try JSONSerialization.jsonObject(with: request) as! Fields
                precondition(body["query"] as? String == "" && body["limit"] as? Int == 32)
                precondition((body["after"] as? Int ?? 0) == i * 32)
            }
            print("PASS search continuation order, private edits and stale admission")
        }

        // Deleting a submitted prefix returns to an unfiltered search.
        // Do not start a scan for an empty expression.
        for pattern in [false, true] {
            let request = GalleryQuery(visit: visit, revision: UUID(), text: "", regex: pattern)
            for page in [firstBatch, foreign] {
                let command = GalleryContinuation(request, result: GalleryHits(query: request),
                                                   tail: page, displayed: page.id)
                precondition((command == nil) == (pattern || page.query.isEmpty))
            }
        }

        // Page 1 falls out of the bounded history. First still reaches it directly.
        let long = try (0..<66).map { n in
            let end = 32 * (n + 1)
            return try makePage(((end - 31)...end).map(item), next: end)
        }
        // Pass the old cursor window. The only match is on page 67.
        // Selecting page 3 later must reacquire its now-expired cursor.
        do {
            var batches = long
            for n in 66..<70 {
                let end = 32 * (n + 1)
                var rows = ((end - 31)...end).map(item)
                if n == 66 { rows[0]["title"] = "Night Drive" }
                if n < 69 { batches.append(try makePage(rows, next: end)) }
                else { batches.append(try makePage(rows)) }
            }
            let budget = ListenerSearchWindow.reserved
            precondition(budget == 10_551)
            // Return from a submitted filter to a 70-batch sorted shelf.
            // A deep anchor can be restored only if page 67 is admitted.
            for cutoff in [30, 66, 70] {
                let script = CatalogScript(handshake + [mixed] + batches)
                let session = try ListenerCatalog(channel: script)
                let filtered = try session.load(.search(query))
                precondition(!filtered.query.isEmpty)
                var shelf = [try session.load(.search(""))]
                var anchor: UInt64? = 2113
                var position: UInt64?
                while let tail = shelf.last, let pending = anchor {
                    let count = script.requests.count
                    let left = shelf.count < cutoff ? 16_384 - count : budget + shelf.count
                    let allowed = ListenerSearchWindow.permits(shelf, remaining: left, restart: false)
                    let step = GalleryRefill(tail, displayed: tail.id, target: 70, allowed: allowed)
                    if tail.hasNext {
                        precondition(GalleryRefill(tail, displayed: UUID(), target: 70, allowed: true) == .limited)
                    }
                    if step == .advance {
                        precondition(shelf.count < cutoff)
                        shelf.append(try session.load(.next(tail)))
                    } else {
                        precondition(step == (cutoff == 70 ? .finished : .limited))
                        precondition(!allowed && shelf.count == cutoff && tail.hasNext == (cutoff < 70))
                        if shelf.contains(where: { $0.rows.contains { $0.displayOrder == pending } }) {
                            position = pending
                        }
                        anchor = nil
                        precondition(script.requests.count == count)
                    }
                }
                precondition(anchor == nil && position == (cutoff == 70 ? 2113 : nil))
                precondition(script.requests.count == handshake.count + 1 + cutoff)
            }
            print("PASS long shelf return, reachable anchor and refused refills before and at batch 66")
            // Drive production return without any view callbacks. A
            // redraw-dependent walk used to stall on the waiting label.
            for cutoff in [10, 66, 70] {
                let script = CatalogScript(handshake + batches)
                let session = try ListenerCatalog(channel: script)
                var shelf = [try session.load(.search(""))]
                let done = try await GalleryRefill.walk(to: 70) {
                    shelf.last
                } allowed: {
                    shelf.count < cutoff
                } load: { tail in
                    await Task.yield()
                    shelf.append(try session.load(.next(tail)))
                }
                precondition(done && shelf.count == cutoff)
                precondition(script.requests.count == handshake.count + cutoff)
                for mode in 0...2 {
                    var count = 0
                    let finished = await GalleryRefill.walk(to: 70) {
                        if count == 0 { return shelf[0] }
                        return mode == 0 ? nil : shelf[mode == 1 ? 0 : 2]
                    } allowed: {
                        true
                    } load: { _ in
                        count += 1
                        precondition(count == 1)
                    }
                    precondition(!finished && count == 1)
                }
            }
            print("PASS sorted return without view callbacks, repeated pages, skips and retirement")
            for fault in 0...4 {
                var prefix = Array(batches.prefix(3))
                var second = (33...64).map(item)
                switch fault {
                case 1:
                    second[9]["title"] = "Unrelated edit"
                    prefix[1] = try makePage(second, next: 64)
                case 2:
                    prefix[1] = try makePage(second, next: 64, display: String(repeating: "a", count: 64))
                case 3: prefix[1] = batches[2]
                default: break
                }
                let script = CatalogScript(handshake + batches + prefix, endAt: fault == 4 ? 74 : nil)
                let catalog = try ListenerCatalog(channel: script)
                var loaded = [try catalog.load(.search(query))]
                while let page = loaded.last, page.hasNext {
                    let remaining = 16_384 - script.requests.count
                    func permitted(_ allowance: Int?) -> Bool {
                        ListenerSearchWindow.permits(loaded, remaining: allowance, restart: false)
                    }
                    precondition(permitted(remaining) && permitted(nil) == (page.number < 66))
                    precondition(!permitted(budget + page.number))
                    precondition(permitted(budget + page.number + 1))
                    loaded.append(try catalog.load(.next(page)))
                }
                let last = loaded.last!, earlier = loaded[2]
                precondition(last.number == 70)
                precondition(!ListenerSearchWindow.permits(loaded, remaining: 16_000, restart: false))
                precondition(ListenerSearchWindow.permits(loaded, remaining: 16_000, restart: true))
                precondition(!ListenerSearchWindow.permits(loaded, remaining: budget, restart: true))
                fails(.stale) { _ = try catalog.revisit(earlier, from: last) }
                fails(.stale) { _ = try catalog.revisit(earlier, from: last, afterReplaying: loaded[1...1]) }
                precondition(script.requests.count == 72)
                if fault == 0 {
                    let tracks = loaded.flatMap { $0.rows.map(GalleryTrack.init) }
                    let pattern = GalleryQuery(visit: visit, revision: UUID(), text: "ive$", regex: true)
                    var index = GalleryIndex()
                    let hits = index.find(pattern, in: tracks)!
                    precondition(hits.rows.map(\.order) == [2113] && hits.suggestions == ["Night Drive"])
                    let fresh = try catalog.revisit(earlier, from: last, afterReplaying: loaded.prefix(2))
                    precondition(fresh.id != earlier.id && fresh.rows[0].displayOrder == 65)
                    fails(.stale) { _ = try catalog.prepare(earlier.rows[0]) }
                    precondition(script.active)
                } else {
                    fails(fault == 4 ? .retired : .changed) {
                        _ = try catalog.revisit(earlier, from: last, afterReplaying: loaded.prefix(2))
                    }
                    precondition(!script.active)
                }
                let path = (0..<70).map { $0 * 32 }
                try requests(script, path + (fault == 0 ? [0, 32, 64] : [0, 32]))
            }
            print("PASS search beyond 66, exhausted allowance, replay, stale membership and withdrawal")
        }
        let history = CatalogScript(handshake + long + Array(long.dropLast().reversed()))
        let browser = try ListenerCatalog(channel: history)
        var current = try browser.load(.search(query))
        for _ in 1...65 { current = try browser.load(.next(current)) }
        for _ in 1...64 { current = try browser.load(.previous(current)) }
        precondition(current.number == 2 && !current.hasPrevious)
        fails(.stale) { _ = try browser.load(.previous(current)) }
        current = try browser.load(.first(current))
        precondition(current.number == 1 && !current.hasPrevious && current.hasNext)
        let path = (0...65).map { $0 * 32 }
        try requests(history, path + Array(path.dropLast().reversed()))
    }
}
