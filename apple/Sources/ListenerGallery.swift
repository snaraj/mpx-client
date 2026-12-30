import AVKit
import SwiftUI

private let midnight = Color(red: 0.042, green: 0.049, blue: 0.083)
private let ivory = Color(red: 0.977, green: 0.965, blue: 0.94)
private let mist = Color(red: 0.69, green: 0.71, blue: 0.79)

extension AppIcon {
    var highlight: Color {
        switch self {
        case .cobalt, .night: Color(red: 0.58, green: 0.71, blue: 1)
        case .silver, .graphite: ivory
        case .amethyst, .ultraviolet: Color(red: 0.80, green: 0.68, blue: 1)
        }
    }
}

struct WizardButton: View {
    let icon: AppIcon
    let connected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var scene

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomTrailing) {
                if let body = icon.wizard, let notes = icon.notes {
                    Image(decorative: body, scale: 1).resizable().interpolation(.none)
                    TimelineView(.periodic(from: .now, by: reduced || scene != .active ? 86400 : 0.45)) { clock in
                        let beat = Int(clock.date.timeIntervalSinceReferenceDate / 0.45) % 4
                        Image(decorative: notes, scale: 1).resizable().interpolation(.none)
                            .offset(y: reduced ? 0 : [0, -2, -4, -2][beat])
                    }
                } else { Image(systemName: "music.note").font(.title) }
                Circle().fill(connected ? Color.mint : mist)
                    .frame(width: 7, height: 7).padding(2)
                    .background(midnight, in: Circle())
            }.frame(width: 48, height: 48).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Library options")
            .accessibilityValue(connected ? "Connected" : "Disconnected")
            .accessibilityHint("Manage your connection and customize the library.")
            .accessibilityIdentifier("listener.wizard")
    }
}

// Display labels are grouping hints only. Playback always uses the row's
// transient identity and the channel-bound catalog, including for duplicates.
struct GalleryTrack: Identifiable {
    let id: UUID
    let order: UInt64
    let title, artist, album, mime: String
    let playable: Bool
    var playbackIssue: String? {
        guard !playable else { return nil }
        switch mime {
        case "audio/flac":
            return mpx_stream_flac_available() ? "Unsupported FLAC format" : "FLAC playback isn’t included in this build."
        case "audio/wav": return "Unsupported WAV format"
        case "audio/mpeg": return "MPEG audio isn’t supported."
        default: return "This audio format isn’t supported."
        }
    }
    let key: ListenerRow.PlaylistKey
    func matches(_ text: String) -> Bool {
        text.isEmpty || title.localizedCaseInsensitiveContains(text) ||
            artist.localizedCaseInsensitiveContains(text) || album.localizedCaseInsensitiveContains(text)
    }
    let sleeve: UInt32
    init(_ row: ListenerRow) {
        key = row.playlistKey
        id = row.id
        order = row.displayOrder
        title = row.title
        artist = row.artist
        album = row.album
        mime = row.mime
        playable = row.playable
        let label = artist + "\0" + (album.isEmpty ? title : album)
        sleeve = label.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
    }
}

// A lookup owns only the visible labels in one visit. Neither hits nor
// suggestions can authorize playback. Discard the whole worker on exit.
struct GalleryQuery: Equatable, Sendable {
    let visit: UUID
    let revision: UUID
    let text: String
    let regex: Bool

    // A canonically equivalent edit can change the number of input scalars.
    // Match the cache and display checks when deciding to restart a search.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.visit == rhs.visit && lhs.revision == rhs.revision && lhs.regex == rhs.regex &&
            lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct GalleryHits: Sendable {
    let query: GalleryQuery
    var rows = [GalleryTrack]()
    var suggestions = [String]()
    var problem: String?

    // Keep the original matcher output. If all the results fit in the
    // suggestion limit, avoid listing their titles twice in succession.
    var completions: [String] {
        guard rows.count <= 4 else { return suggestions }
        return suggestions.filter { option in !rows.contains { $0.title == option } }
    }

    // Plain ASCII words have the same meaning in both modes. Do not
    // reinterpret escapes, operators, long expressions or another edit.
    func switched(from active: GalleryQuery) -> Self? {
        guard active == query, problem == nil, (1...128).contains(query.text.utf8.count),
              query.text.utf8.allSatisfy({ byte in
                  switch byte {
                  case 32, 45, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else { return nil }
        let target = GalleryQuery(visit: query.visit, revision: query.revision, text: query.text, regex: !query.regex)
        return Self(query: target, rows: rows, suggestions: suggestions)
    }
}

// The next catalog request is a continuation of the authorized page.
// The search text belongs to the local matcher and never to this request.
struct GalleryContinuation: Equatable {
    let query: GalleryQuery
    let displayed: UUID
    private let number: Int
    private let filter: String
    private let scope: ListenerPage.PlaylistScope?

    init?(_ request: GalleryQuery, result: GalleryHits?, tail: ListenerPage?, displayed: UUID?) {
        guard let result, result.query == request, result.problem == nil,
              let tail, tail.id == displayed,
              !request.text.isEmpty || (!request.regex && !tail.query.isEmpty),
              !tail.query.isEmpty || (tail.hasNext && tail.playlistScope != nil) else { return nil }
        self.query = request
        self.displayed = tail.id
        self.number = tail.number
        self.filter = tail.query
        self.scope = tail.playlistScope
    }

    // Wait once for an edit to settle. Subsequent pages still wait for
    // matching, publication checks and any higher-priority player action.
    func follows(_ prior: Self?) -> Bool {
        guard let prior else { return false }
        return query.visit == prior.query.visit && query.regex == prior.query.regex &&
            query.text.utf8.elementsEqual(prior.query.text.utf8) &&
            filter.utf8.elementsEqual(prior.filter.utf8) &&
            number == prior.number + 1 && scope == prior.scope
    }
}

// Restoring a metered shelf can need more pages than ordinary scrolling.
// A denied refill must release the anchor and expose the partial shelf.
enum GalleryRefill: Equatable {
    case advance, finished, limited

    init(_ tail: ListenerPage, displayed: UUID?, target: Int, allowed: Bool) {
        if !tail.hasNext || tail.number >= target {
            self = .finished
        } else if tail.query.isEmpty && tail.id == displayed && allowed {
            self = .advance
        } else {
            self = .limited
        }
    }

    // The next step belongs to the page reply, even when the view
    // still shows the same placeholder. Refuse a repeated, skipped or
    // restarted page instead of chasing a cursor that did not progress.
    @MainActor static func walk(to target: Int, current: () -> ListenerPage?,
                                allowed: () -> Bool,
                                load: (ListenerPage) async throws -> Void) async rethrows -> Bool {
        var previous = 0
        while !Task.isCancelled, let tail = current(), tail.query.isEmpty,
              !tail.restarted, tail.number == previous + 1 {
            let step = GalleryRefill(tail, displayed: tail.id, target: target, allowed: allowed())
            guard step == .advance else { return true }
            previous = tail.number
            try await load(tail)
        }
        return false
    }
}

struct GalleryIndex {
    private struct Block {
        var bytes = [UInt8]()
        var count = 0
    }
    // Match a repeated label once, then project that answer back onto
    // every copy in display order. Three fields share each Rust mask.
    private var slots = [(title: Int, artist: Int, album: Int)]()
    private var blocks = [Block]()
    private var visit: UUID?
    private var revision: UUID?
    // A short edit history makes Backspace and retyping inexpensive. Limit
    // both the number of entries and the total count of row copies.
    private struct Selection {
        let rows: [GalleryTrack]
        var edits: [(GalleryQuery, [String])]
    }
    private var recent = [Selection]()
    // A necessary condition for selective patterns. Every outer alternative
    // must end in at least four literal ASCII bytes followed by $. Escapes
    // and classes can change the meaning of delimiters, so leave those to
    // the full scan. Rust still checks the syntax and matches every candidate.
    private struct Ending {
        let block: Int
        let range: Range<Int>
        let label: String
        var positions = [Int]()
    }
    private var labels = [Ending]()
    private var endings = [UInt32: [Int]]()
    private var columns = [Int: [GalleryTrack]]()
    private var columnRows = 0

    private static func endingKeys(_ bytes: [UInt8]) -> [UInt32]? {
        var depth = 0
        var run = 0
        var key = UInt32(0)
        var keys = [UInt32]()
        var anchored = false
        for c in bytes {
            switch c {
            case 32, 45, 48...57, 95, 97...122: // space, hyphen, digit, underscore, lowercase
                key = key << 8 | UInt32(c)
                run += 1
                anchored = false
                continue
            case 40: depth += 1
            case 41:
                guard depth > 0 else { return nil }
                depth -= 1
            case 124 where depth == 0:
                guard anchored else { return nil }
            case 36, 42, 43, 46, 63, 94, 124: break
            default: return nil
            }
            anchored = c == 36 && run >= 4 && depth == 0
            if anchored && !keys.contains(key) {
                guard keys.count < 8 else { return nil }
                keys.append(key)
            }
            key = 0
            run = 0
        }
        return anchored ? keys : nil
    }

    private mutating func narrowed(_ query: GalleryQuery, rows: [GalleryTrack]) -> GalleryHits? {
        // This path accepts only short printable ASCII. Use the ordinary
        // Unicode and escape checks for everything outside that subset.
        guard query.text.utf8.count <= 256, slots.count == rows.count else { return nil }
        let text = Array(query.text.utf8)
        guard let keys = Self.endingKeys(text) else { return nil }
        var ids = [Int]()
        var bytes = [UInt8]()
        var count = 0
        for key in keys {
            guard let bucket = endings[key] else { continue }
            for id in bucket {
                let entry = labels[id]
                count += entry.positions.count
                guard ids.count < 32, count <= 512, bytes.count + entry.range.count <= 4096 else { return nil }
                bytes.append(contentsOf: blocks[entry.block].bytes[entry.range])
                ids.append(id)
            }
        }
        // Even zero candidates must pass the expression through Rust.
        let triples = max(1, (ids.count + 2) / 3)
        for _ in ids.count..<(3 * triples) { bytes.append(0) }
        var masks = [UInt8](repeating: 0, count: triples)
        guard mpx_search_matches(text, UInt32(text.count), true, bytes, UInt32(bytes.count),
                                 &masks, UInt32(triples)) == 0 else { return nil }
        var matched = [Int]()
        for i in ids.indices where masks[i / 3] & (1 << (i % 3)) != 0 {
            matched.append(ids[i])
        }

        var hits = GalleryHits(query: query)
        guard !matched.isEmpty else { return hits }
        // Sort by first appearance, including artist/album/title priority
        // within a row. The same label can occur in two or three fields.
        if matched.count > 1 {
            matched.sort { labels[$0].positions[0] < labels[$1].positions[0] }
        }
        let first = matched[0]
        if matched.count == 1, let column = columns[first] {
            hits.rows = column
        } else {
            let positions = matched.count == 1 ? labels[first].positions :
                matched.flatMap { labels[$0].positions }.sorted()
            hits.rows.reserveCapacity(positions.count)
            var prior = -1
            for p in positions where p / 3 != prior {
                prior = p / 3
                hits.rows.append(rows[prior])
            }
            if matched.count == 1 && hits.rows.count >= 4 && columnRows + hits.rows.count <= 2112 {
                columns[first] = hits.rows
                columnRows += hits.rows.count
            }
        }
        for id in matched {
            if hits.suggestions.count == 4 { break }
            let entry = labels[id]
            let name = entry.label
            let printable = name.utf8.count <= 256 && name.utf8.allSatisfy { 32 <= $0 && $0 <= 126 }
            if (printable || ListenerCatalog.accepts(name)) && !hits.suggestions.contains(name) &&
                !blocks[entry.block].bytes[entry.range.dropLast()].elementsEqual(text) {
                hits.suggestions.append(name)
            }
        }
        return hits
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    mutating func find(_ query: GalleryQuery, in rows: [GalleryTrack]) -> GalleryHits? {
        guard !Task.isCancelled else { return nil }
        // Only an exact, previously validated edit can use this short path.
        if visit == query.visit, revision == query.revision {
            if query.regex && !labels.isEmpty && query.text.utf8.last == 36,
               let hits = narrowed(query, rows: rows) {
                return Task.isCancelled ? nil : hits
            }
            for page in recent.reversed() {
                if let (_, options) = page.edits.last(where: {
                    $0.0.regex == query.regex && $0.0.text.utf8.elementsEqual(query.text.utf8)
                }) {
                    return GalleryHits(query: query, rows: page.rows, suggestions: options)
                }
            }
        }
        var hits = GalleryHits(query: query)
        guard ListenerCatalog.accepts(query.text) else {
            hits.problem = "Use up to 256 characters on one line."
            return hits
        }
        guard !query.text.isEmpty else { hits.rows = rows; return hits }
        if query.regex {
            // Do not turn an unsupported escape such as \D into \d.
            var escaped = false
            for c in query.text {
                if escaped && c.isLetter && !"dsw".contains(c) {
                    hits.problem = "Use \\d for digits, \\s for spaces or \\w for word characters."
                    return hits
                }
                escaped = !escaped && c == "\\"
            }
        }
        let text = Self.folded(query.text)
        guard !text.isEmpty else { hits.problem = "Type a letter, number or symbol."; return hits }
        let bytes = Array(text.utf8)
        if visit != query.visit || revision != query.revision {
            visit = query.visit
            recent.removeAll(keepingCapacity: true)
            blocks.removeAll()
            revision = nil
            slots.removeAll(keepingCapacity: true)
            labels.removeAll()
            endings.removeAll()
            columns.removeAll()
            columnRows = 0
            let indexEndings = (512...2112).contains(rows.count)
            var unique = [Data: Int]()
            var next = Block()
            func slot(_ label: String) -> Int {
                // Swift string equality ignores some differences in scalars.
                // Keep them distinct until normalization, as for the query.
                let key = Data(label.utf8)
                if let slot = unique[key] { return slot }
                let index = unique.count
                unique[key] = index
                let start = next.bytes.count
                next.bytes.append(contentsOf: Self.folded(label).utf8)
                next.bytes.append(0)
                if indexEndings {
                    let range = start..<next.bytes.count
                    labels.append(Ending(block: blocks.count, range: range, label: label))
                    if range.count >= 5 {
                        let key = next.bytes[range.dropLast().suffix(4)].reduce(UInt32(0)) {
                            $0 << 8 | UInt32($1)
                        }
                        endings[key, default: []].append(index)
                    }
                }
                if index % 3 == 2 {
                    next.count += 1
                    // Short, distinct labels can fill the native row budget
                    // before the byte budget. End only on a complete triple.
                    if next.count == 2112 || next.bytes.count >= 96 * 1024 {
                        blocks.append(next)
                        next = Block()
                    }
                }
                return index
            }
            for row in rows {
                if Task.isCancelled { return nil }
                let fields = (title: slot(row.title), artist: slot(row.artist), album: slot(row.album))
                if indexEndings {
                    let start = slots.count * 3
                    labels[fields.artist].positions.append(start)
                    labels[fields.album].positions.append(start + 1)
                    labels[fields.title].positions.append(start + 2)
                }
                slots.append(fields)
            }
            // Complete the last triple. An empty shelf must still check syntax.
            let used = unique.count % 3
            if used != 0 || rows.isEmpty {
                next.bytes.append(contentsOf: repeatElement(0, count: 3 - used))
                next.count += 1
            }
            if next.count > 0 { blocks.append(next) }
            revision = query.revision
        }
        var masks = [UInt8]()
        for block in blocks {
            if Task.isCancelled { return nil }
            var matches = [UInt8](repeating: 0, count: block.count)
            let status = mpx_search_matches(bytes, UInt32(bytes.count), query.regex,
                                            block.bytes, UInt32(block.bytes.count),
                                            &matches, UInt32(block.count))
            guard status == 0 else {
                hits.problem = status == 1 ? "Finish the pattern to see matches." :
                    "Try a shorter, simpler pattern."
                return hits
            }
            masks.append(contentsOf: matches)
        }
        guard slots.count == rows.count, !Task.isCancelled else { return nil }
        func matched(_ index: Int) -> Bool {
            masks[index / 3] & (1 << (index % 3)) != 0
        }
        for (i, fields) in slots.enumerated() {
            if i.isMultiple(of: 256), Task.isCancelled { return nil }
            let mask = (matched(fields.title) ? 1 : 0) | (matched(fields.artist) ? 2 : 0) |
                (matched(fields.album) ? 4 : 0)
            guard mask != 0 else { continue }
            let row = rows[i]
            hits.rows.append(row)
            if hits.suggestions.count >= 4 { continue }
            for (bit, label) in [(2, row.artist), (4, row.album), (1, row.title)] where
                mask & bit != 0 && !label.isEmpty && ListenerCatalog.accepts(label) &&
                !hits.suggestions.contains(label) && hits.suggestions.count < 4 &&
                Self.folded(label) != text {
                hits.suggestions.append(label)
            }
        }
        guard !Task.isCancelled else { return nil }
        // Many adjacent prefixes select identical rows. Share that array
        // while keeping each edit's suggestions and matching mode separate.
        let edit = (query, hits.suggestions)
        if let i = recent.lastIndex(where: {
            $0.rows.count == hits.rows.count && $0.rows.elementsEqual(hits.rows) { $0.id == $1.id }
        }) {
            var selection = recent.remove(at: i)
            selection.edits.append(edit)
            hits.rows = selection.rows
            recent.append(selection)
        } else {
            recent.append(Selection(rows: hits.rows, edits: [edit]))
        }
        while recent.reduce(0, { $0 + $1.rows.count }) > 2112 { recent.removeFirst() }
        if recent.reduce(0, { $0 + $1.edits.count }) > 16 {
            recent[0].edits.removeFirst()
            if recent[0].edits.isEmpty { recent.removeFirst() }
        }
        return hits
    }
}

private actor GalleryLookup {
    private var index = GalleryIndex()
    func find(_ query: GalleryQuery, in rows: [GalleryTrack]) -> GalleryHits? {
        index.find(query, in: rows)
    }
}

struct GalleryGroup: Identifiable {
    // The lead row anchors scrolling. Keep the selection independent of
    // that row when sorting or filtering changes the lead.
    enum Key: Hashable {
        case album(String, String), artist(String), unnamed(UInt64)
    }

    let key: Key
    let lead: GalleryTrack
    var tracks: [GalleryTrack]
    var id: UInt64 { lead.order }

    static func collect(_ tracks: [GalleryTrack], byArtist: Bool = false, adjacent: Bool = false) -> [Self] {
        var indices = [Key: Int]()
        var result = [Self]()
        for track in tracks {
            let key: Key
            if byArtist {
                key = track.artist.isEmpty ? .unnamed(track.order) : .artist(track.artist)
            } else {
                key = track.album.isEmpty ? .unnamed(track.order) : .album(track.artist, track.album)
            }
            // A returning album must not move a new track above the
            // previous tail in Feed. Other views group across all pages.
            if let index = indices[key], !adjacent || index == result.count - 1 {
                result[index].tracks.append(track)
            } else {
                indices[key] = result.count
                result.append(Self(key: key, lead: track, tracks: [track]))
            }
        }
        return result
    }
}

// Locally drawn record sleeves. The restricted listener has no artwork scope.
// They never trigger a media read or masquerade as publisher-supplied covers.
private struct Sleeve: View {
    let seed: UInt32
    var cached = false

    // Draw the signature at display resolution, never into a cached tile.
    static func sign(_ signature: GraphicsContext, size: CGSize) {
        guard size.width >= 88 else { return }
        let fontSize = min(36, max(12, 3520 / size.width))
        // The canvas uses 320 drawing units. Honor Dynamic Type in screen
        // points at accessibility sizes, fitting even the narrowest sleeve.
        let enlarged = signature.environment.dynamicTypeSize.isAccessibilitySize
        let font: Font = enlarged ? .caption.weight(.semibold) : .system(size: fontSize, weight: .semibold)
        let mark = Text(verbatim: "MPX illustration").font(font).foregroundColor(.white)
        let text = signature.resolve(mark)
        let bounds = text.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
        let scale = enlarged ? min(320 / size.width, 290 / max(1, bounds.width)) : 1
        let rise = bounds.height * scale + 12
        let shade = Gradient(stops: [
            .init(color: midnight.opacity(0.86), location: 0),
            .init(color: midnight.opacity(0.75), location: 0.42),
            .init(color: midnight.opacity(0), location: 1),
        ])
        signature.fill(Path(CGRect(x: 0, y: 320 - rise * 2.5, width: 320, height: rise * 2.5)),
                       with: .linearGradient(shade, startPoint: CGPoint(x: 0, y: 320),
                                             endPoint: CGPoint(x: 0, y: 320 - rise * 2.5)))
        var ink = signature
        ink.translateBy(x: 15, y: 309)
        ink.scaleBy(x: scale, y: scale)
        ink.draw(text, at: .zero, anchor: .bottomLeading)
    }

    private static let stocks: [[UInt32]] = [
        [0x172e52,0xff855f,0xffdc87,0x8359ac], [0x163434,0x54977e,0xd2edbd,0xeb804d],
        [0x321e45,0xd479ad,0xffcd8d,0xa483db], [0x172d7c,0x426fff,0xd4e9fe,0x74ded4],
        [0x341c23,0xcb4432,0xf8bc75,0xe98ca1], [0x241939,0x6947ac,0xebb3e2,0xf6693a],
        [0x112833,0x357897,0xf1ddb0,0xf2785a], [0x341e34,0xb92a54,0xffb466,0xffdfa7]
    ]
    var body: some View {
        Canvas(opaque: true) { c, size in
            c.scaleBy(x: size.width / 320, y: size.height / 320)
            let tones = Self.stocks[Int((seed >> 8) % 8)].map { value in
                Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
                      blue: Double(value & 255) / 255)
            }
            let frame = CGRect(x: 0, y: 0, width: 320, height: 320)
            let signature = c
            // Orient the drawing independently of the palette. Keep its
            // attribution upright and stable across tile sizes and visits.
            c.translateBy(x: 160, y: 160)
            c.rotate(by: .degrees(Double((seed &* 2_654_435_769) >> 30) * 90))
            c.translateBy(x: -160, y: -160)
            let x = CGFloat(84 + seed % 155)
            func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x-r, y: y-r, width: r*2, height: r*2))
            }
            c.fill(Path(frame), with: .linearGradient(Gradient(colors: [tones[0], tones[1], tones[2]]),
                startPoint: .zero, endPoint: CGPoint(x: 75, y: 300)))
            switch (seed >> 16) % 6 {
            case 0:
                c.fill(circle(x, 145, 84), with: .color(tones[2]))
                for k in 0..<55 {
                    let y = CGFloat(165 + k*4)
                    var line = Path()
                    line.move(to: CGPoint(x: -2, y: y))
                    line.addCurve(to: CGPoint(x: 322, y: y-30),
                        control1: CGPoint(x: 156, y: y-130+CGFloat(k)*2),
                        control2: CGPoint(x: x, y: y+91-CGFloat(k)*3))
                    c.stroke(line, with: .color(k % 5 == 0 ? tones[3] : tones[0]), lineWidth: 3)
                }
            case 1:
                c.fill(Path(frame), with: .color(tones[2]))
                // Vary the orbit and the companion independently so
                // nearby records can share a palette without looking alike.
                c.translateBy(x: 160, y: 160)
                c.rotate(by: .degrees(Double((seed >> 9) % 360)))
                c.translateBy(x: -160, y: -160)
                for i in 0..<16 {
                    let r = CGFloat(220-12*i)
                    let path = circle(x+CGFloat(i)*3, 220-CGFloat(i)*6, r)
                    c.fill(path, with: .color(tones[(i/4)%4]))
                    c.stroke(path, with: .color(tones[2].opacity(0.7)), lineWidth: 1)
                }
                let radius = CGFloat(18 + seed % 43)
                c.fill(circle(82, 75, radius), with: .color(tones[3]))
            case 2:
                c.fill(circle(x, 124, 62), with: .color(tones[2]))
                for k in 0..<6 {
                    var ridge = Path()
                    ridge.move(to: CGPoint(x: 0, y: 320))
                    for j in 0...64 {
                        let a = CGFloat(j) / 64
                        let y = 157 + CGFloat(k)*23 + 41*sin(a*4 + CGFloat(k)*0.9)
                        ridge.addLine(to: CGPoint(x: a*320, y: y + 8*cos(a*15 + x)))
                    }
                    ridge.addLine(to: CGPoint(x: 320, y: 320))
                    ridge.closeSubpath()
                    c.fill(ridge, with: .color(tones[k % 2 == 0 ? 0 : 3].opacity(0.58+Double(k)*0.075)))
                }
            case 3:
                c.fill(Path(frame), with: .color(tones[2]))
                for i in 0..<7 {
                    let edge = CGFloat(i) * 52 - 18
                    var fold = Path()
                    fold.move(to: CGPoint(x: edge, y: 0))
                    fold.addLine(to: CGPoint(x: edge + 92, y: 0))
                    fold.addLine(to: CGPoint(x: edge - x * 0.5, y: 320))
                    fold.closeSubpath()
                    c.fill(fold, with: .color(tones[(i + 1) % 4]))
                }
            case 4:
                c.fill(Path(frame), with: .color(tones[0]))
                for i in 0..<4 {
                    let center = CGFloat(i) * 100 + 6
                    c.fill(circle(center, x, 90), with: .color(tones[1 + i % 3]))
                    c.fill(circle(center, x, 62), with: .color(tones[0]))
                }
            default:
                c.fill(Path(frame), with: .color(tones[0]))
                c.translateBy(x: 160, y: 160)
                c.rotate(by: .degrees(Double(seed % 180)))
                for i in 0..<41 {
                    c.rotate(by: .degrees(8.78))
                    let leaf = Path(ellipseIn: CGRect(x: 26, y: -29, width: x*0.58, height: 68))
                    c.stroke(leaf, with: .color(tones[1+i/14]), lineWidth: 2.5)
                }
                c.fill(circle(0, 0, 19), with: .color(tones[2]))
            }
            if !cached { Self.sign(signature, size: size) }
        }.aspectRatio(1, contentMode: .fit).clipped()
            .accessibilityLabel("MPX illustration")
    }
}

// Dense grids reuse these small drawings across body updates. This cache
// holds only generated illustrations. It never sees artwork or row metadata.
@MainActor
private final class SleeveTiles {
    private let images = NSCache<NSNumber, CGImage>()
    init() {
        images.countLimit = 96
        images.totalCostLimit = 16 * 1024 * 1024
    }

    func image(_ seed: UInt32, pixels: CGFloat) -> CGImage? {
        guard pixels.isFinite, pixels >= 1, pixels <= 768 else { return nil }
        let edge = pixels.rounded()
        let key = NSNumber(value: UInt64(seed) << 32 | UInt64(edge))
        if let image = images.object(forKey: key) { return image }
        let renderer = ImageRenderer(content: Sleeve(seed: seed, cached: true).saturation(0.78)
            .frame(width: edge, height: edge))
        renderer.isOpaque = true
        guard let image = renderer.cgImage else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

// A front may describe only the active selection, never another copy
// with a matching title, artist, album or sequence.
// The button still opens the same songs in the same order. Each
// separately approved edition keeps its full image and its own bounds.
private struct EditionSleeves: View {
    let covers: [ShelfDisplay.Cover]

    static func description(_ covers: [ShelfDisplay.Cover]) -> String {
        let library = covers.filter(\.external).count
        if library == covers.count { return "\(library) library covers" }
        if library == 0 { return "\(covers.count) embedded covers" }
        return "\(covers.count) edition covers, \(covers.count - library) embedded, \(library) from the library"
    }

    var body: some View {
        let columns = covers.count <= 4 ? 2 : covers.count <= 9 ? 3 : 4
        let rows = (covers.count + columns - 1) / columns
        let frame = RoundedRectangle(cornerRadius: 9, style: .continuous)
        frame.fill(midnight).overlay { frame.fill(ivory.opacity(0.065)) }
            .overlay { frame.strokeBorder(ivory.opacity(0.16), lineWidth: 0.75) }
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { bounds in
                    let width = bounds.size.width
                    let gap = max(4, width * 0.018)
                    let side = max(0, (width - CGFloat(columns + 1) * gap) / CGFloat(columns))
                    VStack(spacing: gap) {
                        ForEach(0..<rows, id: \.self) { row in
                            HStack(spacing: gap) {
                                ForEach(row * columns..<min(covers.count, (row + 1) * columns), id: \.self) { index in
                                    Image(decorative: covers[index].image, scale: 1)
                                        .resizable().scaledToFit().frame(width: side, height: side)
                                }
                            }
                        }
                    }
                    .frame(width: width, height: bounds.size.height)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.description(covers))
            .accessibilityIdentifier("listener.editions")
    }
}

// Resolve the image and its spoken source together. In Artists the
// playing recording can be any member, even when only the lead has a preview.
@MainActor
struct GallerySleeve {
    let changing: Bool
    let front: CGImage?
    let covers: [ShelfDisplay.Cover]

    init(row: GalleryTrack, group: GalleryGroup?, playing: UUID?, front: @autoclosure () -> CGImage?,
         switching: Bool, opening: Bool, covers: @autoclosure () -> [ShelfDisplay.Cover]) {
        let selected = playing.map { id in
            row.id == id || group?.tracks.contains { $0.id == id } == true
        } ?? false
        changing = (selected && switching) || opening
        self.front = selected && !changing ? front() : nil
        self.covers = self.front == nil && !changing ? covers() : []
    }

    func label(current: Bool) -> String {
        guard current else { return description }
        return changing ? "Now playing" : "Now playing, " + description
    }

    var description: String {
        if changing { return "" }
        if front != nil { return "Embedded front cover" }
        if covers.count > 1 { return EditionSleeves.description(covers) }
        guard let entry = covers.first else { return "MPX illustration" }
        return entry.external ? "Library cover" : "Embedded cover"
    }
}

private struct SelectedSleeve: View {
    let row: GalleryTrack
    let image: CGImage?
    var preview: ShelfDisplay.Cover?
    var tiles: SleeveTiles?
    @Environment(\.displayScale) private var scale

    var body: some View {
        if let image {
            Color.black.aspectRatio(1, contentMode: .fit).overlay {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel("Embedded front cover")
                .accessibilityIdentifier("listener.front")
        } else if let approved = preview?.image {
            Color.black.aspectRatio(1, contentMode: .fit).overlay {
                GeometryReader { box in
                    let cover = Image(decorative: approved, scale: 1).resizable()
                    let side = min(box.size.width, box.size.height)
                    // The independently approved raster is at most 128 px.
                    // Preserve its complete edges in a fixed-size detail
                    // layout, including when authority changes mid-scroll.
                    ZStack {
                        if side > 212 {
                            let edge = min(288, max(212, side * 0.75))
                            cover.scaledToFill().frame(width: side, height: side)
                                .clipped().blur(radius: 34, opaque: true).opacity(0.46)
                            cover.interpolation(.high).scaledToFit()
                                .frame(width: edge, height: edge)
                                .shadow(color: .black.opacity(0.3), radius: 15, y: 8)
                        } else {
                            cover.scaledToFit()
                        }
                    }.frame(width: side, height: side).clipped()
                }
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel(preview?.external == true ? "Library cover" : "Embedded cover")
                .accessibilityIdentifier("listener.preview")
        } else if let tiles {
            Color.clear.aspectRatio(1, contentMode: .fit).overlay {
                GeometryReader { box in
                    if let tile = tiles.image(row.sleeve, pixels: box.size.width * scale) {
                        Image(decorative: tile, scale: scale).resizable()
                            .overlay {
                                Canvas { context, size in
                                    context.scaleBy(x: size.width / 320, y: size.height / 320)
                                    Sleeve.sign(context, size: size)
                                }.allowsHitTesting(false)
                            }
                    } else {
                        Sleeve(seed: row.sleeve).saturation(0.78)
                    }
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel("MPX illustration")
        } else { Sleeve(seed: row.sleeve).saturation(0.78) }
    }
}

// Lists live only on this shelf. An occurrence is distinct even when the same
// recording appears twice. Neither a playlist nor a display row grants playback.
struct VisitPlaylists {
    struct Entry: Identifiable {
        let id = UUID()
        let key: ListenerRow.PlaylistKey
    }
    struct Playlist: Identifiable {
        let id = UUID()
        var name: String
        var entries = [Entry]()
    }
    typealias Position = (name: String, index: Int, count: Int)
    var position: Position? {
        guard let playing else { return nil }
        for list in lists {
            if let i = list.entries.firstIndex(where: { $0.id == playing }) {
                return (list.name, i + 1, list.entries.count)
            }
        }
        return nil
    }

    private(set) var lists = [Playlist]()
    private var scope: ListenerPage.PlaylistScope?
    var selected: UUID?
    var playing: UUID?
    var endHandled = false

    func continuing(_ phase: ListenerPlayer.Phase, hasNext: Bool) -> Bool {
        !endHandled && phase == .ended && hasNext
    }

    mutating func update(_ page: ListenerPage?, connected: Bool) {
        guard connected else { self = Self(); return }
        // A pending or empty search has no revision. Never resolve entries
        // until a current page positively identifies the same catalog again.
        guard let next = page?.playlistScope else { return }
        if next != scope { self = Self(); scope = next }
    }

    func matches(_ page: ListenerPage?) -> Bool {
        scope != nil && scope == page?.playlistScope
    }

    func accepts(_ text: String, editing: UUID? = nil) -> Bool {
        problem(text, editing: editing) == nil
    }

    func problem(_ text: String, editing: UUID?) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Enter a playlist name." }
        if name.utf8.count > 192 { return "Use a shorter playlist name." }
        if name.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.generalCategory == .control }) {
            return "Remove line breaks or hidden control characters."
        }
        if lists.contains(where: { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            return "You already have a playlist with this name."
        }
        return nil
    }

    mutating func save(_ list: Playlist) {
        guard scope != nil, accepts(list.name, editing: list.id) else { return }
        var copy = list
        copy.name = list.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = lists.firstIndex(where: { $0.id == list.id }) {
            let old = lists[i]
            if let playing, old.entries.contains(where: { $0.id == playing }),
               !copy.entries.contains(where: { $0.id == playing }) { self.playing = nil }
            lists[i] = copy
        } else {
            lists.insert(copy, at: 0)
        }
    }

    mutating func remove(_ id: UUID) {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { return }
        if lists.remove(at: index).entries.contains(where: { $0.id == playing }) { playing = nil }
        if selected == id { selected = nil }
    }

    @discardableResult mutating func add(_ row: GalleryTrack, to id: UUID) -> UUID? {
        guard row.playable, let i = lists.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = Entry(key: row.key)
        var list = lists.remove(at: i)
        list.entries.append(entry)
        lists.insert(list, at: 0)
        return entry.id
    }

    // Use occurrence ID for position, then resolve against the current page.
    // The player's own select/refresh path remains the sole playback authority.
    func neighbor(of entry: UUID, forward: Bool, rows: [ListenerRow.PlaylistKey: GalleryTrack]) -> Entry? {
        for list in lists {
            guard var i = list.entries.firstIndex(where: { $0.id == entry }) else { continue }
            while true {
                i += forward ? 1 : -1
                guard list.entries.indices.contains(i) else { return nil }
                let item = list.entries[i]
                if rows[item.key]?.playable == true { return item }
            }
        }
        return nil
    }
}

private struct PlaylistCover: View {
    let sleeves: [UInt32]
    var body: some View {
        Group {
            if sleeves.isEmpty {
                ZStack {
                    Rectangle().fill(ivory.opacity(0.075))
                    Image(systemName: "music.note.list").font(.title2).foregroundStyle(mist)
                }
            } else if sleeves.count == 1 {
                Sleeve(seed: sleeves[0])
            } else {
                VStack(spacing: 1) {
                    ForEach(0..<2) { y in
                        HStack(spacing: 1) {
                            ForEach(0..<2) { x in
                                Sleeve(seed: sleeves[(y * 2 + x + (sleeves.count == 2 ? y : 0)) % sleeves.count])
                            }
                        }
                    }
                }
            }
        }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }
}

private struct PlaylistSheet: Identifiable {
    enum Action {
        case create(GalleryTrack?), edit(UUID), addTo(UUID), chooseList(GalleryTrack)
    }
    let id = UUID()
    let source: UUID
    let action: Action
}

private struct PlaylistEditor: View {
    typealias Playlist = VisitPlaylists.Playlist
    @Binding var book: VisitPlaylists
    let rows: [ListenerRow.PlaylistKey: GalleryTrack]
    let existing: Bool
    @ViewState var draft: Playlist
    let submit: (Playlist) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var confirming = false
    @ViewState private var discarding = false
    private var dirty: Bool {
        guard let list = book.lists.first(where: { $0.id == draft.id }) else { return !draft.name.isEmpty }
        return draft.name != list.name || !draft.entries.elementsEqual(list.entries) { $0.id == $1.id }
    }
    @FocusState private var typing: Bool

    var body: some View {
        Form {
            Section {
                TextField("Playlist name", text: $draft.name)
                    .focused($typing).accessibilityIdentifier("listener.listName")
                    .onSubmit {
                        if valid { submit(draft) }
                        else { typing = true }
                    }
                if !draft.name.isEmpty, let message = book.problem(draft.name, editing: draft.id) {
                    Text(message).font(.callout).foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("listener.nameProblem")
                }
            } footer: {
                Text("Playlists last until you leave this library.")
            }
            if existing {
                Section("Play order") {
                    ForEach(Array(draft.entries.enumerated()), id: \.element.id) { index, entry in
                        HStack {
                            VStack(spacing: 3) {
                                Text(String(index + 1)).font(.footnote.monospacedDigit())
                                if book.playing == entry.id {
                                    Image(systemName: "waveform").font(.caption)
                                        .accessibilityLabel("Now playing")
                                }
                            }.frame(minWidth: 22).foregroundStyle(book.playing == entry.id ? Color.accentColor : mist)
                            if let row = rows[entry.key] {
                                VStack(alignment: .leading) {
                                    Text(verbatim: row.title)
                                    Text(verbatim: [row.artist, row.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(mist)
                                }
                            } else { Text("Outside loaded results").foregroundStyle(mist) }
                            Spacer()
                            Menu {
                                Button("Move up") { move(entry, by: -1) }.disabled(entry.id == draft.entries.first?.id)
                                Button("Move down") { move(entry, by: 1) }.disabled(entry.id == draft.entries.last?.id)
                                Button("Remove", role: .destructive) { draft.entries.removeAll { $0.id == entry.id } }
                            } label: {
                                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                            }.accessibilityLabel("Options for track \(index + 1)")
                                .accessibilityIdentifier("listener.entryOptions." + String(index + 1))
                        }
                    }.onMove { draft.entries.move(fromOffsets: $0, toOffset: $1) }
                        .onDelete { draft.entries.remove(atOffsets: $0) }
                }
                Button("Delete playlist", role: .destructive) { confirming = true }
                    .confirmationDialog("Delete this playlist?", isPresented: $confirming) {
                        Button("Delete playlist", role: .destructive) { book.remove(draft.id); dismiss() }
                    }
            }
        }.navigationTitle(existing ? "Edit playlist" : "New playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if dirty { discarding = true } else { dismiss() }
                    }.accessibilityIdentifier("listener.cancelEdit")
                        .alert("Discard changes?", isPresented: $discarding) {
                            Button("Discard changes", role: .destructive) { dismiss() }
                            Button("Keep editing", role: .cancel) {}
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing ? "Done" : "Create") { submit(draft) }.disabled(!valid)
                        .accessibilityIdentifier("listener.saveList")
                }
            }.onAppear { typing = !existing }
            .interactiveDismissDisabled(dirty)
    }

    private var valid: Bool { book.accepts(draft.name, editing: draft.id) }
    private func move(_ entry: VisitPlaylists.Entry, by offset: Int) {
        guard let i = draft.entries.firstIndex(where: { $0.id == entry.id }),
              draft.entries.indices.contains(i + offset) else { return }
        draft.entries.swapAt(i, i + offset)
    }
}

private struct PlaylistPicker: View {
    let tracks: [GalleryTrack]
    let selected: VisitPlaylists.Playlist?
    let preview: (GalleryTrack) -> ShelfDisplay.Entry?
    let add: (GalleryTrack) -> Void
    let more: (() -> Void)?
    @ViewState private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rows = tracks.filter { $0.playable && $0.matches(search) }
        let counts = Dictionary(grouping: selected?.entries ?? [], by: \.key).mapValues(\.count)
        List {
            if rows.isEmpty {
                Text("No matches in loaded music. Try a library search in Tracks.").foregroundStyle(mist)
            }
            ForEach(rows) { row in
                let n = counts[row.key, default: 0]
                Button { add(row) } label: {
                    HStack(spacing: 12) {
                        SelectedSleeve(row: row, image: nil, preview: preview(row)?.cover).frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: row.title).font(.body.weight(.medium))
                            Text(verbatim: [row.artist, row.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(mist)
                        }.multilineTextAlignment(.leading)
                        Spacer()
                        VStack(spacing: 2) {
                            Image(systemName: "plus").font(.subheadline).foregroundStyle(mist).accessibilityHidden(true)
                            if n > 0 {
                                Text("×\(n)").font(.caption).foregroundStyle(Color.accentColor)
                                    .accessibilityLabel("Added \(n) times")
                            }
                        }
                    }.padding(.vertical, 5).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityHint("Add this track to the playlist.")
                    .accessibilityIdentifier("listener.add." + String(row.order))
            }
            if let more { Button("Load more tracks", action: more).frame(minHeight: 44) }
        }.contentMargins(.bottom, 60, for: .scrollContent)
            .searchable(text: $search, prompt: "Search loaded music")
            .navigationTitle("Add tracks")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("listener.doneAdding")
                }
            }
    }
}

enum GalleryLayout: String, CaseIterable, Identifiable {
    case feed = "Feed", albums = "Albums", artists = "Artists", tracks = "Tracks", playlists = "Playlists", matrix = "Matrix"
    var id: Self { self }
}

/// Display data for one authorized search. A page refresh replaces row IDs
/// even when all the titles and copy keys stay the same.
struct GalleryResults {
    private(set) var source: UUID?
    private(set) var tracks = [GalleryTrack]()
    private(set) var groups = [GalleryGroup]()
    private var rendered = [UUID]()
    private(set) var revision = UUID()
    private var sorting: UUID?
    private var prefix: UUID?

    func current(_ pages: [ListenerPage], includingAppend: Bool = false) -> Bool {
        guard !rendered.isEmpty, pages.count == rendered.count ||
            (includingAppend && pages.count == rendered.count + 1) else { return false }
        return pages.prefix(rendered.count).lazy.map(\.id).elementsEqual(rendered)
    }

    // A successful revisit has compared the whole ordered response with
    // its predecessor, including exact labels. Derive a new display from
    // current rows alone. Do not carry an old ID or artwork across pages.
    func rechecked(_ hits: GalleryHits, in pages: [ListenerPage], for request: GalleryQuery,
                   sorted: Bool, playableOnly: Bool) -> GalleryHits? {
        guard request == hits.query, request.visit == source, request.revision == revision,
              hits.problem == nil, pages.count == rendered.count, !rendered.isEmpty,
              onlyPlayable == playableOnly, sortLocale == (sorted ? Locale.current : nil),
              !current(pages) else { return nil }
        // Match only an ordered subsequence of the prior display. A stale
        // callback with the same playlist keys cannot supply another row.
        var positions = [UInt64: Int]()
        var index = 0
        for prior in tracks {
            if index == hits.rows.count { break }
            guard hits.rows[index].id == prior.id else { continue }
            guard positions.updateValue(index, forKey: prior.order) == nil else { return nil }
            index += 1
        }
        guard index == hits.rows.count else { return nil }
        var output = GalleryHits(query: request, rows: hits.rows)
        for (page, expected) in zip(pages, rendered) {
            guard page.id == expected || page.rechecked == expected else { return nil }
            for row in page.rows {
                guard let index = positions.removeValue(forKey: row.displayOrder) else { continue }
                let old = hits.rows[index]
                guard row.playlistKey == old.key else { return nil }
                if page.id == expected {
                    guard row.id == old.id else { return nil }
                } else {
                    output.rows[index] = GalleryTrack(row)
                }
            }
        }
        guard positions.isEmpty else { return nil }
        for option in hits.suggestions {
            guard let label = output.rows.lazy.flatMap({ [$0.artist, $0.album, $0.title] })
                .first(where: { $0.utf8.elementsEqual(option.utf8) }) else { return nil }
            output.suggestions.append(label)
        }
        return output
    }

    // Keep visible matches stationary while the next batch is indexed.
    // Only an unchanged, ordered prefix can survive a revision change.
    func canShow(_ old: GalleryQuery, for current: GalleryQuery) -> Bool {
        sameRows(old, current) && old.text.utf8.elementsEqual(current.text.utf8)
    }

    // A word search sends the unchanged draft, never the rows shown
    // underneath it. One checked append can change their order while
    // the matcher is running. Those sorted rows must stay inert.
    func canSendWords(_ old: GalleryQuery, for current: GalleryQuery) -> Bool {
        !current.regex && !current.text.isEmpty && ListenerCatalog.accepts(current.text) &&
            old.text.utf8.elementsEqual(current.text.utf8) && canRetain(old, for: current)
    }

    private func sameRows(_ old: GalleryQuery, _ current: GalleryQuery) -> Bool {
        current.visit == source && current.revision == revision &&
            old.visit == current.visit && old.regex == current.regex &&
            (old.revision == revision || old.revision == prefix)
    }

    // During refinement the last display can remain for one lookup.
    // It is inert until the query and the authorized rows both match.
    func canRetain(_ old: GalleryQuery, for current: GalleryQuery, options: [String] = []) -> Bool {
        // A sorted append can move earlier rows. Keep the old display
        // inert until the updated order is known, avoiding a blank shelf.
        if old.revision == sorting, old.visit == source, current.visit == source,
           current.revision == revision, old.regex == current.regex,
           old.text.utf8.elementsEqual(current.text.utf8) { return true }
        return sameRows(old, current) && (current.text.utf8.starts(with: old.text.utf8) ||
            old.text.utf8.starts(with: current.text.utf8) || options.contains(current.text))
    }
    private var onlyPlayable = false
    private var sortLocale: Locale?

    // Resolve the current display rows again after a page refresh. A group
    // key is a navigation hint, never permission to reuse a recording.
    func detail(_ key: GalleryGroup.Key?, source: UUID) -> GalleryGroup? {
        guard let key, source == self.source else { return nil }
        return groups.first { $0.key == key }
    }

    mutating func update(_ pages: [ListenerPage], source: UUID, layout: GalleryLayout,
                         sorted: Bool, playableOnly: Bool) {
        let locale = sorted ? Locale.current : nil
        let ids = pages.map(\.id)
        let reuse = self.source == source && onlyPlayable == playableOnly && sortLocale == locale &&
            ids.starts(with: rendered) && ids.count <= rendered.count + 1
        if !reuse { tracks = [] }
        for page in pages.dropFirst(reuse ? rendered.count : 0) {
            for row in page.rows where !playableOnly || row.playable {
                let track = GalleryTrack(row)
                if sorted && reuse {
                    insertByTitle(track)
                } else {
                    tracks.append(track)
                }
            }
        }
        if sorted && !reuse {
            tracks.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        let append = reuse && ids.count == rendered.count + 1 && !rendered.isEmpty
        prefix = append && !sorted ? revision : nil
        sorting = append && sorted ? revision : nil
        self.source = source
        rendered = ids
        revision = UUID()
        onlyPlayable = playableOnly
        sortLocale = locale
        switch layout {
        case .tracks, .playlists: groups = []
        case .artists: groups = GalleryGroup.collect(tracks, byArtist: true)
        case .feed, .albums, .matrix: groups = GalleryGroup.collect(tracks, adjacent: layout == .feed)
        }
    }

    // At most one new batch (32 rows). Insert after existing ties so a
    // repeated title keeps exactly the order of a full stable sort.
    private mutating func insertByTitle(_ track: GalleryTrack) {
        var low = 0, high = tracks.count
        while low < high {
            let mid = (low + high) / 2
            if track.title.localizedStandardCompare(tracks[mid].title) == .orderedAscending {
                high = mid
            } else {
                low = mid + 1
            }
        }
        tracks.insert(track, at: low)
    }
}

// A forward hint is scoped to one visit and shelf. Resolve again on use.
// It contains neither a row nor a capability to start playback.
struct GalleryTrail: Equatable {
    enum Destination: Equatable {
        case group(GalleryGroup.Key), playlist(UUID)
    }
    let visit: UUID
    let layout: GalleryLayout
    let destination: Destination

    func matches(_ source: UUID, layout: GalleryLayout, results: GalleryResults,
                 book: VisitPlaylists) -> Bool {
        guard source == visit, layout == self.layout, results.source == source else { return false }
        switch destination {
        case .group(let key): return results.detail(key, source: source) != nil
        case .playlist(let id): return book.lists.contains { $0.id == id }
        }
    }
}

// Use actual travel to commit. A fast flick over the threshold followed by
// a reversal must not become a dismissal based on an earlier velocity.
struct GalleryPull {
    let selection: UUID
    let minimizing: Bool
    private(set) var travel: CGFloat

    init?(selection: UUID, minimizing: Bool, translation: CGSize) {
        let travel = minimizing ? translation.height : -translation.height
        guard travel > abs(translation.width), travel.isFinite else { return nil }
        self.selection = selection
        self.minimizing = minimizing
        self.travel = travel
    }

    // Keep the receiver through a reversal in an already accepted pull.
    // A new direction or selection must qualify independently.
    static func tracking(selection: UUID, minimizing: Bool, translation: CGSize, previous: Self?) -> Self? {
        if let valid = Self(selection: selection, minimizing: minimizing, translation: translation) {
            return valid
        }
        guard var prior = previous, prior.selection == selection, prior.minimizing == minimizing else { return nil }
        prior.travel = 0
        return prior
    }

    static func blockNewTouches(expanded: Bool, fraction: CGFloat, pulling: Bool) -> Bool {
        pulling || fraction != (expanded ? 1 : 0)
    }

    func commits(height: CGFloat, projected: CGFloat) -> Bool {
        let threshold = min(128, max(72, height / 5))
        return travel >= threshold && (minimizing ? projected : -projected) >= threshold
    }
}

// Keep a covered scroll view at its original size and offset. Opacity
// alone can leave its UIKit scroll surface in the accessibility hit test.
private struct ShelfLayer: ViewModifier {
    let covered: Bool
    var reveal = false
    func body(content: Content) -> some View {
        GeometryReader { area in
            content.frame(width: area.size.width, height: area.size.height)
                .offset(x: covered && !reveal ? -area.size.width : 0)
                .animation(nil, value: covered && !reveal)
                .disabled(covered)
                .accessibilityHidden(covered)
                .allowsHitTesting(!covered)
        }.clipped()
    }
}

#if os(iOS)
// UIKit keeps the initiating touch on its original recognizer. A new finger
// must hit neither the moving controls nor a track underneath them.
private struct PlayerTouchShield: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = true
        view.accessibilityElementsHidden = true
        view.accessibilityIdentifier = "listener.motionShield"
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif

// Drive visibility and position from the same presentation value. In
// particular the shelf must stay behind the panel until the last frame,
// even when SwiftUI has already committed the changed accessibility tree.
private struct PlayerPresentation<Shelf: View, Panel: View>: View, Animatable {
    nonisolated var fraction: CGFloat
    let height: CGFloat
    let expanded: Bool
    let pulling: Bool
    @ViewBuilder let shelf: Shelf
    @ViewBuilder let panel: Panel

    nonisolated var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View {
        ZStack {
            shelf.modifier(ShelfLayer(covered: expanded, reveal: fraction < 1))
            if expanded || fraction > 0 {
                panel.transition(.identity)
                    .offset(y: height * (1 - fraction))
                    .accessibilityHidden(!expanded)
                    .allowsHitTesting(expanded)
            }
            #if os(iOS)
            if GalleryPull.blockNewTouches(expanded: expanded, fraction: fraction, pulling: pulling) {
                PlayerTouchShield().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.identity).accessibilityHidden(true)
            }
            #endif
        }.clipped()
    }
}

// A multiline text change (including paste or dictation) can cancel a
// queued search, but it can never authorize a source request.
struct GallerySearchDraft {
    var text = "" {
        didSet {
            if pending && !text.utf8.elementsEqual(oldValue.utf8) { pending = false }
        }
    }
    private(set) var pending = false

    // Done may arrive as a newline in a wrapping field. It can dismiss
    // the keyboard, even when the original text remains unchanged.
    mutating func edit(_ value: String) -> Bool {
        guard value.contains(where: \.isNewline) else { text = value; return true }
        pending = false
        let lines = value.split(whereSeparator: \.isNewline)
        if !text.utf8.elementsEqual(lines.joined(separator: "").utf8) {
            text = lines.joined(separator: " ")
        }
        return false
    }

    mutating func cancel() { pending = false }

    mutating func submit(local: Bool, browsing: Bool) -> String? {
        pending = false
        guard !local, ListenerCatalog.accepts(text) else { return nil }
        pending = browsing
        return browsing ? nil : text
    }

    mutating func resume(local: Bool) -> String? {
        guard pending else { return nil }
        return submit(local: local, browsing: false)
    }
}

// SwiftUI's nearest scroll target can be a clipped row. Save the
// first whole row in the current order when entering search. Only
// its position survives a search, never an old selection or cover.
struct GalleryViewport {
    private var visible = Set<UUID>()

    static func contains(_ height: CGFloat, in view: CGRect?) -> Bool {
        guard let view, height > 0 else { return false }
        return view.minY <= 0.5 && view.maxY >= height - 0.5
    }

    mutating func update(_ id: UUID, visible present: Bool) {
        if present { visible.insert(id) } else { visible.remove(id) }
    }

    mutating func replace(_ old: UUID, with id: UUID) {
        if visible.remove(old) != nil { visible.insert(id) }
    }

    func first(in rows: [GalleryTrack], fallback: UInt64?) -> UInt64? {
        guard !visible.isEmpty else { return fallback }
        return rows.first { visible.contains($0.id) }?.order ?? fallback
    }
}

/// A source host supplies a foreground visit. Only the host can grant another
/// selection. The single-selection path never acquires that capability.
struct ListenerShelf: View {
    let player: ListenerPlayer
    var disconnect: (() -> Void)?
    var returnToResults: (() async -> Void)?
    var switchTrack: ((UUID, UUID, UUID) async -> Void)?
    var nextBatch: ((UUID, UUID) async -> Void)?
    var cancelConnection: (() -> Void)?
    var reconnect: (() -> Void)?
    var connectionMessage: String?
    var forget: (() -> Void)?
    var display: ShelfDisplay? { player.previews.display }
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var type
    @AppStorage("MPX.gallery.layout") private var layout = GalleryLayout.feed
    @ViewState private var showingOptions = false
    @ViewState private var showingIcons = false
    @ViewState private var pendingForget = false
    @ViewState private var searching = false
    @ViewState private var input = GallerySearchDraft()
    private var draft: String { input.text }
    @FocusState private var focused: Bool
    @ViewState private var playableOnly = false
    @ViewState private var selectedGroup: GalleryGroup.Key?
    @ViewState private var expanded = false
    @ViewState private var forward: GalleryTrail?
    @ViewState private var preserveShelf = false
    @ViewState private var detailTrack: UInt64?
    @ViewState private var detailEntry: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.2))) private var pull: GalleryPull?
    @AccessibilityFocusState private var playerFocus: Bool?
    @ViewState private var searchKeyboard = false
    @ViewState private var pendingExpansion: UUID?
    @ViewState private var book = VisitPlaylists()
    @ViewState private var sheet: PlaylistSheet?
    @ViewState private var added: (list: UUID, entry: UUID, name: String)?
    @ViewState private var listRows = [ListenerRow.PlaylistKey: GalleryTrack]()
    @ViewState private var results = GalleryResults()
    @ViewState private var tiles = SleeveTiles()
    @ViewState private var cover: (selection: UUID, image: CGImage?)?
    @ViewState private var openingCover: ListenerRow.PlaylistKey?

    private var decodingCover: Bool {
        guard let stream = player.stream, stream.recording.active, stream.front != nil else { return false }
        return cover?.selection != stream.selection
    }

    private func preview(_ row: GalleryTrack) -> ShelfDisplay.Entry? {
        guard player.connected, displayedSource == source,
              !replacing, results.current(player.pages, includingAppend: true) else { return nil }
        return player.projectedVisits[row.id]?.projectedEntry(row) ?? display?.entry(for: row, source: source)
    }

    private var activeFront: CGImage? {
        guard let cover, let stream = player.stream, !replacing, player.connected,
              source == displayedSource, stream.selection == cover.selection,
              stream.recording.active else { return nil }
        return cover.image
    }
    private var displayedSource: UUID? { results.source }
    private var tracks: [GalleryTrack] { results.tracks }
    @ViewState private var listKey = UUID()
    @ViewState private var sorted = false
    @AppStorage("MPX.gallery.compact") private var compactArt = false
    // Keep only the outgoing display details during a switch. Never retain
    // the stream, recording or authority in view state.
    private struct Outgoing {
        let source: UUID
        let track: GalleryTrack
        let format: Format
        let elapsed: Double
        let position: VisitPlaylists.Position?
        let next: UUID?
    }
    @ViewState private var outgoing: Outgoing?
    private var replacing: Bool { outgoing?.source == source && player.connected }
    @ViewState private var localSearch = false
    @ViewState private var regex = false
    @ViewState private var hits: GalleryHits?
    @ViewState private var priorSearchPage: GalleryContinuation?
    @ViewState private var pendingSearch: Task<Void, Never>?
    @ViewState private var scheduledSearch: SearchWork?
    @ViewState private var lookup = GalleryLookup()
    @ViewState private var viewport = GalleryViewport()
    @ViewState private var scrollAnchor: UInt64?
    @ViewState private var unfilteredAnchor: UInt64?
    @ViewState private var restore: UUID?
    @ViewState private var incompleteReturn: UUID?
    @ViewState private var priorBatchCount = 0

    private var icon: AppIcon { IconSystem.device?.used ?? .night }
    private var tint: Color { icon.highlight }
    private var query: String { player.pages.last?.query ?? "" }
    private var queryChanged: Bool { !query.utf8.elementsEqual(draft.utf8) }
    private var source: UUID { player.generation }
    private var playing: GalleryTrack? { player.stream.map { GalleryTrack($0.recording.row) } }

    private var validPull: GalleryPull? {
        guard let pull, pull.selection == player.stream?.selection, pull.minimizing == expanded,
              !replacing, source == displayedSource, sheet == nil, !showingOptions else { return nil }
        return pull
    }

    private func playerDrag(minimizing: Bool, height: CGFloat) -> some Gesture {
        let selection = player.stream?.selection
        let visit = source
        return DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($pull) { value, state, _ in
                guard let selection else { state = nil; return }
                state = GalleryPull.tracking(selection: selection, minimizing: minimizing,
                                             translation: value.translation, previous: state)
            }
            .onEnded { value in
                guard let selection, selection == player.stream?.selection, visit == source,
                      !replacing, sheet == nil, !showingOptions, expanded == minimizing,
                      let motion = GalleryPull(selection: selection, minimizing: minimizing, translation: value.translation),
                      motion.commits(height: height, projected: value.predictedEndTranslation.height) else { return }
                withAnimation(reduced ? nil : .easeOut(duration: 0.2)) { expanded = !minimizing }
            }
    }

    @ViewBuilder private var playback: some View {
        if replacing, let outgoing {
            GalleryPlayback(player: player, row: outgoing.track, format: outgoing.format,
                            tint: tint, steps: GallerySteps(),
                            listPosition: availableLists ? outgoing.position : nil, lastPosition: outgoing.elapsed)
        } else if let stream = player.stream {
            GalleryPlayback(player: player, row: GalleryTrack(stream.recording.row),
                            format: stream.format, tint: tint, steps: steps(for: stream),
                            listPosition: availableLists ? book.position : nil, front: activeFront,
                            preview: preview(GalleryTrack(stream.recording.row)), decoding: decodingCover)
                .id(stream.recording.row.id)
        }
    }

    var body: some View {
        GeometryReader { area in
            let drag = validPull
            let height = max(1, area.size.height)
            let travel = reduced ? 0 : min(1, (drag?.travel ?? 0) / height)
            PlayerPresentation(fraction: expanded ? 1 - travel : travel, height: height,
                               expanded: expanded, pulling: drag != nil) {
                VStack(spacing: 0) {
                    header(playing: false, height: height)
                    library
                    if !expanded && sheet == nil { addition }
                    if replacing, let outgoing {
                        HStack {
                            ChangingSleeve().frame(width: 44)
                            miniCredits(outgoing.track)
                            Spacer()
                            ChangingTrack().frame(maxWidth: 100)
                        }.padding(.horizontal, 16).padding(.vertical, 8).background(ivory.opacity(0.09)).background(midnight)
                    } else if let stream = player.stream { mini(stream, height: height) }
                }
            } panel: {
                VStack(spacing: 0) {
                    header(playing: true, height: height)
                    playback
                }.background(midnight)
                    #if os(iOS)
                    .overlay(alignment: .top) {
                        Capsule().fill(mist.opacity(0.54)).frame(width: 36, height: 4)
                            .padding(.horizontal, 6).padding(.bottom, 8).contentShape(Rectangle())
                            .gesture(playerDrag(minimizing: true, height: height))
                            .accessibilityHidden(true)
                    }
                    #endif
                    .accessibilityAction(.escape) { expanded = false }
            }
        }.frame(maxWidth: 780, maxHeight: .infinity)
            .frame(maxWidth: .infinity).foregroundStyle(ivory).tint(tint)
            .background(midnight.ignoresSafeArea()).preferredColorScheme(.dark)
            .modifier(CreditReader())
            .sheet(item: $sheet) { playlistSheet($0).dynamicTypeSize(type) }
            .sheet(isPresented: $showingOptions, onDismiss: {
                if pendingForget { pendingForget = false; forget?() }
            }) { options.dynamicTypeSize(type) }
            .onChange(of: player.pages.map(\.id), initial: true) {
                if !results.current(player.pages) { rebuild() }
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                if searching && focused { searchKeyboard = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                searchKeyboard = false
                if let pendingExpansion, pendingExpansion == player.stream?.selection,
                   !replacing, !focused, source == displayedSource {
                    expanded = true
                }
                pendingExpansion = nil
            }
            #endif
            .onChange(of: expanded) {
                pendingExpansion = nil
                if expanded { focused = false }
                playerFocus = player.stream == nil ? nil : expanded
            }
            .onChange(of: layout) {
                forward = nil
                selectedGroup = nil
                book.selected = nil
                unfilteredAnchor = nil
                viewport = GalleryViewport()
                scrollAnchor = nil
                restore = nil
                incompleteReturn = nil
                rebuild()
                listKey = UUID()
            }
            .onChange(of: Array(draft.utf8)) {
                priorSearchPage = nil
                preserveShelf = false
                forward = nil
            }
            .onChange(of: player.phase) {
                if player.phase == .results, let text = input.resume(local: searchLocally) {
                    search(text)
                }
            }
            .onChange(of: source) {
                display?.update(source: source, pages: player.pages)
                openingCover = nil
                cover = nil
                tiles = SleeveTiles()
                forward = nil
                detailTrack = nil
                detailEntry = nil
                preserveShelf = false
                pendingExpansion = nil
                searchKeyboard = false
                focused = false
                playerFocus = nil
                priorSearchPage = nil
                lookup = GalleryLookup()
                input.cancel()
                hits = nil
                regex = false
                book = VisitPlaylists()
                sheet = nil
                added = nil
                listRows.removeAll()
                input.text = ""
                searching = false
                selectedGroup = nil
                expanded = false
                outgoing = nil
                localSearch = false
                scrollAnchor = nil
                unfilteredAnchor = nil
                viewport = GalleryViewport()
                restore = nil
                incompleteReturn = nil
                // A deep scroll offset belongs to the old authorization.
                // Recreate the scroll view so a short recovery action is visible.
                listKey = UUID()
                pendingForget = false
                showingOptions = false
                playableOnly = false
                sorted = false
                rebuild()
            }
            .onChange(of: player.stream?.recording.row.id, initial: true) {
                if player.stream != nil && searching && !localSearch {
                    focused = false
                    input.cancel()
                    // A committed library filter still owns its open album.
                    // Switch to local matches only when that text changes.
                    preserveShelf = !regex && !queryChanged
                    localSearch = true
                }
                if player.stream == nil && !replacing { book.playing = nil }
                if player.stream == nil && !replacing && localSearch {
                    localSearch = false
                    regex = false
                    input.text = query
                    searching = !query.isEmpty
                }
                if !replacing {
                    if player.stream == nil {
                        pendingExpansion = nil
                        expanded = false
                    } else { showPlayer() }
                }
                if player.stream != nil {
                    if replacing { book.playing = outgoing?.next }
                    outgoing = nil
                    focused = false
                }
            }
            .onChange(of: player.phase) {
                if player.phase != .browsing && player.phase != .preparing { openingCover = nil }
                // Only the end event advances. Later edits can enable Next
                // without automatically leaving the finished recording.
                book.endHandled = player.phase == .ended
                guard book.endHandled, scene == .active, availableLists, book.playing != nil,
                      !replacing, let stream = player.stream else { return }
                steps(for: stream)?.next?()
            }
            .onChange(of: playableOnly) { rebuild() }
            .onChange(of: sorted) { rebuild() }
            .onChange(of: scene) {
                if scene != .active {
                    display?.withdraw()
                    player.stop()
                }
            }
            .onChange(of: searchWork, initial: true) { scheduleSearch() }
            .onDisappear {
                pendingSearch?.cancel()
                pendingSearch = nil
                scheduledSearch = nil
                display?.withdraw()
                player.stop()
            }
            .task(id: player.stream?.selection) {
                cover = nil
                guard let stream = player.stream, let bytes = stream.front,
                      stream.recording.active else { return }
                let key = source
                let image = await FrontDecoder.shared.decode(bytes)
                guard !Task.isCancelled, source == key, player.connected,
                      player.stream?.selection == stream.selection, stream.recording.active else { return }
                cover = (stream.selection, image)
            }
            .task(id: player.active) {
                while player.active {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    player.sample()
                }
            }
    }

    private func rebuild() {
        let pages = player.pages
        display?.update(source: source, pages: pages)
        if !book.matches(pages.last) {
            added = nil
            sheet = nil
        }
        book.update(pages.last, connected: player.connected)
        let checked = refreshedMatches
        results.update(pages, source: source, layout: layout, sorted: sorted, playableOnly: playableOnly)
        if let checked, let active = liveQuery {
            hits = GalleryHits(query: active, rows: checked.rows, suggestions: checked.suggestions)
        }
        if !book.lists.isEmpty || sheet != nil {
            listRows = Dictionary(tracks.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        } else { listRows.removeAll() }
        if selectedGroup != nil && results.detail(selectedGroup, source: source) == nil {
            self.selectedGroup = nil
        }
    }

    private func finishRestore(_ anchor: UInt64) {
        if let tail = player.pages.last, tail.query.isEmpty, tail.hasNext,
           tail.number < priorBatchCount, !player.canContinueSearch {
            incompleteReturn = tail.id
        }
        if !queryChanged && player.connected && tracks.contains(where: { $0.order == anchor }) {
            scrollAnchor = anchor
        }
        restore = nil
    }

    private var showingPartialReturn: Bool {
        guard let incompleteReturn, player.connected, !queryChanged else { return false }
        return player.pages.last?.id == incompleteReturn
    }

    private func refill(_ request: UUID, anchor: UInt64, source key: UUID, target: Int) async {
        let reached = await GalleryRefill.walk(to: target) {
            guard key == source, restore == request, player.connected, player.phase == .results,
                  !queryChanged, let tail = player.pages.last, player.page?.id == tail.id else { return nil }
            return tail
        } allowed: {
            player.canContinueSearch
        } load: { tail in
            await player.load(.next(tail), source: key, displayed: tail.id)
        }
        guard key == source, restore == request else { return }
        guard reached else {
            restore = nil
            return
        }
        if !results.current(player.pages) { rebuild() }
        finishRestore(anchor)
    }

    private var queryText: Binding<String> {
        Binding(get: { input.text }, set: { value in
            if !input.edit(value) { focused = false }
        })
    }

    // Start playback immediately. While the search keyboard is leaving,
    // keep transport in the mini player until the panel has its full height.
    private func showPlayer() {
        focused = false
        if searchKeyboard, let stream = player.stream {
            pendingExpansion = stream.selection
        } else { expanded = true }
    }

    private func header(playing: Bool, height: CGFloat) -> some View {
        HStack(spacing: 9) {
            WizardButton(icon: icon, connected: player.connected) { showingOptions = true }
            if searching && !playing {
                forwardButton
                TextField(regex ? "Pattern" : "Search music", text: queryText,
                          prompt: Text(regex ? "Pattern" : "Search").foregroundColor(mist),
                          axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.plain).focused($focused).autocorrectionDisabled()
                    .submitLabel(.done).onSubmit { focused = false }
                    .accessibilityLabel(regex ? "Search by regular expression" : "Search music")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .onTapGesture { focused = true }
                    .accessibilityIdentifier("listener.query")
                Button {
                    input.cancel()
                    priorSearchPage = nil
                    if let active = liveQuery, let replacement = hits?.switched(from: active) {
                        hits = replacement
                    }
                    regex.toggle()
                    focused = true
                } label: {
                    Text(".*").font(.system(size: 21, weight: .bold, design: .monospaced))
                        .foregroundStyle(regex ? midnight : mist).frame(width: 44, height: 44)
                        .background(regex ? tint : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }.accessibilityLabel("Pattern search")
                    .accessibilityValue(regex ? "On" : "Off")
                    .accessibilityIdentifier("listener.regex")
                Button(action: clearSearch) { symbol("xmark") }
                    .accessibilityLabel("Clear search").accessibilityIdentifier("listener.clearSearch")
            } else {
                let confirming = playing && sheet == nil && additionIndex != nil
                Text(playing ? "Now playing" : "Library").font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .gesture(playerDrag(minimizing: true, height: height), including: playing ? .gesture : .none)
                    #endif
                    .opacity(confirming ? 0 : 1).accessibilityHidden(confirming)
                    .overlay(alignment: .leading) { if confirming { addition } }
                if playing {
                    if availableLists, let playing = self.playing, !replacing {
                        Button { addAction(playing) } label: { symbol("text.badge.plus") }
                            .accessibilityLabel("Add to playlist").accessibilityIdentifier("listener.addPlaying")
                    }
                    Button { expanded = false } label: { symbol("chevron.down") }
                        .accessibilityLabel("Minimize player").accessibilityIdentifier("listener.minimize")
                        .accessibilityFocused($playerFocus, equals: true)
                } else {
                    forwardButton
                    Button {
                        if query.isEmpty {
                            unfilteredAnchor = layout == .tracks
                                ? viewport.first(in: tracks, fallback: scrollAnchor) : scrollAnchor
                            priorBatchCount = player.pages.count
                            if !sorted, let anchor = unfilteredAnchor, let batch = player.pages.first(where: {
                                $0.rows.contains { $0.displayOrder == anchor }
                            }) {
                                priorBatchCount = min(priorBatchCount, batch.number + 1)
                            }
                        }
                        preserveShelf = false
                        localSearch = player.stream != nil
                        searching = true
                        focused = true
                    } label: { symbol("magnifyingglass") }
                        .accessibilityLabel(player.stream == nil ? "Search library" : "Search loaded music")
                        .accessibilityIdentifier("listener.search")
                        .disabled(restore != nil || (player.phase != .results && player.stream == nil))
                }
            }
        }.buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 4)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 20, weight: .medium))
            .accessibilityHidden(true)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func search(_ text: String) {
        guard ListenerCatalog.accepts(text), let page = player.page, player.phase == .results else { return }
        let key = source
        focused = false
        if text.utf8.elementsEqual(query.utf8) { return }
        incompleteReturn = nil
        let anchor = text.isEmpty ? unfilteredAnchor : nil
        let request = UUID()
        let target = priorBatchCount
        restore = anchor == nil ? nil : request
        scrollAnchor = nil
        selectedGroup = nil
        forward = nil
        listKey = UUID()
        Task { @MainActor in
            await player.load(.search(text), source: key, displayed: page.id)
            if let anchor {
                await refill(request, anchor: anchor, source: key, target: target)
            }
        }
    }

    @ViewBuilder private var tabs: some View {
        if type.isAccessibilitySize { viewMenu }
        else {
            ViewThatFits(in: .horizontal) {
                standardTabs(spacing: 12).padding(.horizontal, 20)
                standardTabs(spacing: 8).padding(.horizontal, 16)
                viewMenu
            }
        }
    }

    private var viewMenu: some View {
        Menu {
            Picker("Library view", selection: $layout) {
                ForEach(GalleryLayout.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
        } label: {
            HStack {
                Text(layout.rawValue).font(.headline)
                #if os(iOS)
                Image(systemName: "chevron.down")
                #endif
            }.frame(minHeight: 44).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 20).accessibilityHint("Choose a library view.")
            .accessibilityIdentifier("listener.view")
    }

    private func standardTabs(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(GalleryLayout.allCases) { mode in
                Button {
                    selectedGroup = nil
                    layout = mode
                } label: {
                    Text(mode.rawValue).font(.subheadline.weight(.semibold))
                        .foregroundStyle(mode == layout ? ivory : mist)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if mode == layout { Capsule().fill(tint).frame(height: 2).padding(.bottom, 3) }
                        }
                }.buttonStyle(.plain).accessibilityAddTraits(mode == layout ? .isSelected : [])
                    .accessibilityIdentifier("listener.mode." + mode.rawValue)
            }
        }.fixedSize(horizontal: true, vertical: false).padding(.bottom, 4)
    }

    private var openGroup: GalleryGroup? {
        guard player.connected, player.phase != .failed, connectionMessage == nil, !player.pages.isEmpty else { return nil }
        return results.detail(selectedGroup, source: source)
    }

    private var openList: VisitPlaylists.Playlist? {
        guard layout == .playlists, !searching, availableLists else { return nil }
        return book.lists.first { $0.id == book.selected }
    }

    private var inDetail: Bool { !showingMatches && (openGroup != nil || openList != nil) }

    private func hint(_ destination: GalleryTrail.Destination) -> GalleryTrail {
        GalleryTrail(visit: source, layout: layout, destination: destination)
    }

    private func canOpen(_ item: GalleryTrail) -> Bool {
        guard !showingMatches, !replacing, player.connected, player.phase != .failed, connectionMessage == nil,
              layout != .playlists || (!searching && availableLists) else { return false }
        return item.matches(source, layout: layout, results: results, book: book)
    }

    private func open(_ item: GalleryTrail) {
        guard canOpen(item) else { return }
        if forward != item {
            detailTrack = nil
            detailEntry = nil
        }
        forward = item
        switch item.destination {
        case .group(let key): selectedGroup = key
        case .playlist(let id): book.selected = id
        }
    }

    private func back() {
        selectedGroup = nil
        book.selected = nil
    }

    @ViewBuilder private var forwardButton: some View {
        if let forward, !inDetail, canOpen(forward) {
            Button { open(forward) } label: { symbol("chevron.forward") }
                .buttonStyle(.plain).foregroundStyle(tint)
                .accessibilityLabel("Forward").accessibilityHint("Reopen the last library detail.")
                .accessibilityIdentifier("listener.forward")
        }
    }

    private var shelf: some View {
        VStack(spacing: 0) {
            if showingMatches {
                let live = liveQuery
                let checked = live == nil ? refreshedMatches : nil
                if let request = live ?? checked?.query { loadedResults(request, checked: checked) }
                else {
                    ScrollView { pendingMatches.padding(.horizontal, 20) }
                }
            } else {
                tabs
                orderControl
                if showingPartialReturn {
                    Text("Only part of the library loaded. Refine your search.")
                        .font(.callout).foregroundStyle(mist)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20)
                        .accessibilityIdentifier("listener.partialReturn")
                }
                catalogResults
            }
        }
    }

    @ViewBuilder private var orderControl: some View {
        if (playableOnly || sorted) && (layout != .playlists || searching) {
            Button {
                sorted = false
                playableOnly = false
            } label: {
                Label([playableOnly ? "Playable" : "", sorted ? "Loaded tracks A–Z" : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "), systemImage: "xmark.circle.fill")
                    .font(.subheadline.bold()).fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 48).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(tint).padding(.horizontal, 16)
                .accessibilityHint("Clear filter and sorting.")
                .accessibilityIdentifier("listener.clearOrder")
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            orderControl
            if let group = openGroup {
                // Restore only on entry. A continuously bound top anchor
                // also moves the viewport when long credits change size.
                let saved = detailTrack
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            searchAdvice
                            release(group, artist: layout == .artists)
                            .onGeometryChange(for: Bool.self) { rect in
                                guard let view = rect.bounds(of: .scrollView(axis: .vertical)) else { return false }
                                return view.minY <= 0
                            } action: { atStart in
                                if atStart && selectedGroup == group.key { detailTrack = nil }
                            }
                                .disabled(queryChanged || player.phase == .preparing || replacing)
                            // Complete a release split across a page boundary. An
                            // unrelated short album must not drain the catalog.
                            if let tail = player.pages.last?.rows.last,
                               group.tracks.contains(where: { $0.id == tail.id }) {
                                moreResults
                            }
                        }.padding(.horizontal, 20)
                            .padding(.top, type.isAccessibilitySize ? 4 : 16)
                            .padding(.bottom, 16)
                    }.scrollDismissesKeyboard(.interactively)
                        .onAppear {
                            if let saved, group.tracks.contains(where: { $0.order == saved }) {
                                proxy.scrollTo(saved, anchor: .top)
                            }
                        }
                }
            } else if let list = openList {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        playlistDetail(list)
                    }.scrollTargetLayout().padding(.horizontal, 20).padding(.vertical, 16)
                }.scrollPosition(id: $detailEntry, anchor: .top)
                    .disabled(queryChanged || player.phase == .preparing || replacing)
            }
        }
    }

    private var editList: some View {
        Button {
            if let list = openList { present(.edit(list.id)) }
        } label: { Text("Edit").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .accessibilityIdentifier("listener.editList")
    }

    private var library: some View {
        #if os(iOS)
        let visit = source
        let presented = Binding(get: { inDetail }, set: { showing in
            if !showing, visit == source, inDetail { back() }
        })
        return NavigationStack {
            shelf.background(midnight).navigationTitle(layout.rawValue)
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(isPresented: presented) {
                    detailPane.background(midnight).navigationTitle(layout.rawValue)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar(.visible, for: .navigationBar)
                        .toolbar {
                            if openList != nil {
                                ToolbarItem(placement: .topBarTrailing) { editList }
                            }
                        }
                }
        }.id(visit)
        #else
        ZStack {
            shelf.modifier(ShelfLayer(covered: inDetail))
            if inDetail {
                VStack(spacing: 0) {
                    HStack {
                        Button(action: back) {
                            Label(layout.rawValue, systemImage: "chevron.backward")
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }.accessibilityIdentifier(openList == nil ? "listener.groupBack" : "listener.listsBack")
                        Spacer()
                        if openList != nil { editList }
                    }.buttonStyle(.plain).foregroundStyle(tint).padding(.horizontal, 20)
                    detailPane
                }
            }
        }
        #endif
    }

    // Keep the underlying shelf hidden between a page arriving and the
    // search index being refreshed. Only current results accept a tap.
    private var showingMatches: Bool {
        searching && player.connected && player.phase != .failed && connectionMessage == nil &&
            displayedSource == source && !player.pages.isEmpty && ((localSearch && !preserveShelf) || regex || queryChanged)
    }

    private var refreshedMatches: GalleryHits? {
        guard showingMatches, let hits, player.pages.count > 0, !results.current(player.pages, includingAppend: true) else { return nil }
        let current = GalleryQuery(visit: source, revision: results.revision, text: draft, regex: regex)
        return results.rechecked(hits, in: player.pages, for: current, sorted: sorted, playableOnly: playableOnly)
    }

    private var liveQuery: GalleryQuery? {
        guard showingMatches, results.current(player.pages, includingAppend: true) else { return nil }
        return GalleryQuery(visit: source, revision: results.revision, text: draft, regex: regex)
    }

    private var loadedMatches: [GalleryTrack] {
        guard let liveQuery, hits?.query == liveQuery else { return [] }
        return hits?.rows ?? []
    }

    private func clearSearch() {
        focused = false
        priorSearchPage = nil
        searching = false
        regex = false
        hits = nil
        if localSearch || player.stream != nil {
            input.text = query
        } else {
            input.text = ""
            if !query.isEmpty || player.phase == .browsing { submit() }
        }
        localSearch = false
        preserveShelf = false
    }

    private var searchLocally: Bool { regex || localSearch || player.stream != nil }

    private func submit() {
        focused = false
        if let text = input.submit(local: searchLocally, browsing: player.phase == .browsing) {
            search(text)
        }
    }

    private func suggestions(_ hits: GalleryHits, _ titles: [String]) -> some View {
        ForEach(titles, id: \.self) { suggestion in
            Button {
                guard visible(hits.query) else { return }
                regex = false
                input.text = suggestion
                focused = true
            } label: {
                Label { Text(verbatim: suggestion) } icon: { Image(systemName: "arrow.up.left") }
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(tint)
                .accessibilityHint("Use this as the search text.")
                .accessibilityIdentifier("listener.suggestion")
        }
    }

    // Cover the first edit and any change for which prior rows are unsafe.
    // These shapes carry no labels or pixels from a previous visit.
    private var pendingMatches: some View { pendingTracks("Searching loaded music…") }

    private func pendingTracks(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(message).font(.subheadline).foregroundStyle(mist)
            ForEach(0..<5, id: \.self) { index in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 7).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().frame(maxWidth: index.isMultiple(of: 2) ? 164 : 124, maxHeight: 10)
                        Capsule().frame(maxWidth: 92, maxHeight: 8)
                    }
                }.foregroundStyle(ivory.opacity(0.09)).accessibilityHidden(true)
            }
        }.padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
            .accessibilityIdentifier("listener.pendingMatches")
    }

    private func canSubmit(_ query: GalleryQuery) -> Bool {
        guard !searchLocally, !input.pending, !replacing,
              player.phase == .browsing || player.phase == .results,
              let current = liveQuery else { return false }
        return results.canSendWords(query, for: current)
    }

    @ViewBuilder private func matchSummary(_ hits: GalleryHits, more: Bool, canSend: Bool) -> some View {
        let count = Text(hits.rows.isEmpty ? (more ? "Checking more music…" : "No matches in loaded music.") :
            (more ? "Matches so far · \(hits.rows.count)" : "\(hits.rows.count) in loaded music"))
            .font(.subheadline).foregroundStyle(mist)
            .padding(.vertical, type.isAccessibilitySize && !hits.completions.isEmpty ? 0 : 8)
            .accessibilityIdentifier("listener.matchCount")
        if searchLocally || draft.isEmpty {
            count
        } else {
            let button = Button {
                guard canSubmit(hits.query) else { return }
                submit()
            } label: {
                Label("Search on server", systemImage: "arrow.up.forward")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityHint("Send these words to match word beginnings across library fields.")
            .accessibilityIdentifier("listener.searchLibrary")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { count; Spacer(); button }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 0) { count; button }
            }
        }
    }

    private struct SearchWork: Equatable {
        let query: GalleryQuery
        let canAdvance: Bool
    }

    private var searchWork: SearchWork? {
        guard let request = liveQuery else { return nil }
        return SearchWork(query: request, canAdvance: results.current(player.pages) &&
            !localSearch && !input.pending && !replacing && !showingOptions &&
            sheet == nil && player.phase == .results && player.canContinueSearch)
    }

    private func continuation(_ request: GalleryQuery) -> GalleryContinuation? {
        guard let work = searchWork, work.query == request, work.canAdvance else { return nil }
        return GalleryContinuation(request, result: hits, tail: player.pages.last, displayed: player.page?.id)
    }

    // A page and a new edit may arrive before the same frame. Both
    // paths read the current query, with at most one job per revision.
    private func scheduleSearch() {
        let work = searchWork
        guard scheduledSearch != work else { return }
        scheduledSearch = work
        pendingSearch?.cancel()
        pendingSearch = work.map { next in Task { await runSearch(next) } }
    }

    // Keep the matcher and its continuation in a single job on the
    // gallery. The result list can be recreated when the first hit arrives
    // or while the keyboard is moving. Neither can strand a checked page.
    private func runSearch(_ work: SearchWork) async {
        guard !Task.isCancelled, work == searchWork else { return }
        let request = work.query
        if hits?.query != request {
            guard let result = await lookup.find(request, in: tracks),
                  !Task.isCancelled, searchWork == work else { return }
            hits = result
        }
        guard work.canAdvance, let step = continuation(request) else { return }
        if step.follows(priorSearchPage) {
            await Task.yield()
        } else {
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        // Cancelling a transport request retires this visit. Once admitted,
        // finish its single exchange even if another edit replaces this task.
        // Only the latest query can display rows or schedule the next request.
        Task { @MainActor in
            guard continuation(step.query) == step, let tail = player.pages.last else { return }
            priorSearchPage = step
            let action: ListenerPageRequest = tail.query.isEmpty ? .next(tail) : .search("")
            await player.load(action, source: step.query.visit, displayed: step.displayed)
            // SwiftUI may coalesce page changes before it observes a
            // new revision. Resume from a checked reply, never from a
            // saved row, a retired visit or a pending playback choice.
            guard source == step.query.visit, player.connected, player.phase == .results,
                  let current = player.page, current.id == player.pages.last?.id,
                  current.id != step.displayed else { return }
            if !results.current(player.pages) { rebuild() }
            scheduleSearch()
        }
    }

    private func loadedResults(_ request: GalleryQuery, checked: GalleryHits?) -> some View {
        let current = checked == nil && hits.map { results.canShow($0.query, for: request) } == true
        let canSend = checked == nil && hits.map { canSubmit($0.query) } == true
        let retain = hits.map { results.canRetain($0.query, for: request, options: $0.suggestions) } == true
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let hits = checked ?? hits, retain {
                    if let problem = hits.problem {
                        Text(problem).foregroundStyle(mist).padding(.top, 16)
                            .accessibilityIdentifier("listener.patternHelp")
                        if hits.query.regex {
                            Button {
                                guard visible(hits.query) else { return }
                                regex = false
                                focused = true
                            } label: {
                                Text("Use plain text").frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(tint)
                                .accessibilityHint("Keep the search text and match it literally.")
                                .accessibilityIdentifier("listener.literal")
                        }
                    } else {
                        let options = hits.completions
                        if !options.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 16) { suggestions(hits, options) }
                                    .fixedSize(horizontal: true, vertical: false)
                                HStack(spacing: 16) { suggestions(hits, options) }
                                    .labelStyle(.titleOnly).font(.callout)
                                    .fixedSize(horizontal: true, vertical: false)
                                if type.isAccessibilitySize {
                                    HStack(spacing: 8) { suggestions(hits, options) }
                                        .labelStyle(.titleOnly).font(.caption).fontWidth(.condensed)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                VStack(alignment: .leading, spacing: 2) { suggestions(hits, options) }
                            }
                            .disabled(!current).allowsHitTesting(current).accessibilityHidden(!current)
                        }
                        let emptyPattern = request.regex && request.text.isEmpty
                        let more = !emptyPattern && !localSearch && !replacing && player.canContinueSearch
                        matchSummary(hits, more: more, canSend: canSend)
                        if !more, !emptyPattern, !localSearch, player.phase == .results, player.stream == nil,
                           let tail = player.pages.last, tail.hasNext || !tail.query.isEmpty {
                            Text("Search reached the limit for this visit. Results cover loaded music only.")
                                .font(.subheadline).foregroundStyle(mist)
                                .accessibilityIdentifier("listener.partialSearch")
                        }
                        ForEach(hits.rows, id: \.order) { row in
                            recording(row, detail: true, request: hits.query)
                                .disabled(!current || replacing || player.phase == .preparing)
                                .allowsHitTesting(current).accessibilityHidden(!current)
                        }
                    }
                } else {
                    pendingMatches
                }
            }.padding(.horizontal, 20)
        }.scrollDismissesKeyboard(.interactively)
            .disabled(!current && !canSend).allowsHitTesting(current || canSend)
            .accessibilityHidden(retain && !current && !canSend)
            .id(hits?.query.text)
    }

    @ViewBuilder private var searchAdvice: some View {
        if !ListenerCatalog.accepts(draft) {
            Text("Use up to 256 characters on one line.").foregroundStyle(tint)
        } else if searching && queryChanged && player.phase == .results &&
                    !player.pages.isEmpty && !input.pending {
            Button("Restore search") { input.text = query }.frame(minHeight: 44)
        }
    }

    private var catalogResults: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                searchAdvice
                if let message = connectionMessage {
                    Text(message).foregroundStyle(mist)
                        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 16)
                    if let reconnect {
                        Button(action: reconnect) {
                            Text("Connect").font(.headline).foregroundStyle(midnight)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(tint, in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("listener.reconnect")
                    }
                } else if player.phase == .failed ||
                            (player.phase == .stopped && !player.connected && disconnect != nil) {
                    Text("Session ended. Choose the library again.").foregroundStyle(mist)
                    if let disconnect { Button("Back to library", action: disconnect).frame(minHeight: 44) }
                } else if restore != nil {
                    // The leading rows of a sorted shelf can change with every
                    // reply. Keep them out of view and the accessibility tree
                    // until the saved position or the last permitted page.
                    pendingTracks("Returning to your place…")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Returning to your place")
                } else if !player.connected || player.pages.isEmpty || source != displayedSource {
                    placeholder
                } else {
                    if player.pages.last?.sourceTagsOnly == true {
                        Text("Showing original tags").font(.callout).foregroundStyle(mist)
                    }
                    if player.pages.last?.restarted == true {
                        Text("Library updated").font(.callout).foregroundStyle(mist)
                    }
                    if tracks.isEmpty {
                        Text(playableOnly ? "No playable matches so far." : "No recordings found.")
                            .foregroundStyle(mist).padding(.vertical, 24)
                    }
                    content.disabled(queryChanged || player.phase == .preparing || replacing)
                        .accessibilityHidden(expanded || inDetail)
                    if selectedGroup == nil && fillingGrid == nil { moreResults }
                }
            }.scrollTargetLayout().padding(.horizontal, 20).padding(.vertical, 16)
        }.scrollPosition(id: $scrollAnchor, anchor: .top).scrollDismissesKeyboard(.interactively).id(listKey)
    }

    private func canBrowse(_ tail: ListenerPage) -> Bool {
        tail.hasNext && tail.number < ListenerSearchWindow.history && player.canContinueSearch
    }

    @ViewBuilder private var moreResults: some View {
        if !showingMatches, layout != .playlists || searching, let tail = player.pages.last, tail.hasNext, player.stream == nil, !replacing, !queryChanged, restore == nil {
            if canBrowse(tail) {
                // A wide grid can fit several batches without the footer
                // leaving the screen. Run once for each visible cursor.
                Color.clear.frame(height: 20)
                    .task(id: tail.id) { advance(tail) }
            } else if !showingPartialReturn {
                Text("Refine your search to see more recordings.").foregroundStyle(mist)
            }
        }
    }

    private var sleeveColumns: [GridItem] {
        let width: CGFloat = layout == .matrix ? 94 : 158
        return [GridItem(.adaptive(minimum: type.isAccessibilitySize ? 255 : width), spacing: 12)]
    }

    private var sleeveCapacity: Int { layout == .albums ? 8 : 18 }

    private var fillingGrid: ListenerPage? {
        guard layout == .albums || layout == .matrix, !results.groups.isEmpty,
              results.groups.count < sleeveCapacity, selectedGroup == nil,
              let tail = player.pages.last, canBrowse(tail),
              player.stream == nil, !replacing, !queryChanged, restore == nil else { return nil }
        return tail
    }

    private func pendingSleeves(from count: Int, loading page: ListenerPage? = nil) -> some View {
        ForEach(count..<sleeveCapacity, id: \.self) { slot in
            VStack(alignment: .leading, spacing: 7) {
                RoundedRectangle(cornerRadius: 9).fill(ivory.opacity(0.055))
                    .aspectRatio(1, contentMode: .fit)
                if layout == .albums || type.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Album title").font(.headline)
                        Text("Artist").font(.subheadline)
                    }.redacted(reason: .placeholder).foregroundStyle(mist)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
                .task(id: page?.id) {
                    // The first empty slot replaces the footer while filling a sparse grid.
                    if slot == count, let page { advance(page) }
                }
        }
    }

    private var placeholder: some View {
        Group {
            if layout == .albums || layout == .matrix {
                LazyVGrid(columns: sleeveColumns, alignment: .leading, spacing: 20) {
                    pendingSleeves(from: 0)
                }
            } else if layout == .tracks {
                pendingTracks("Connecting to library…")
            } else {
                feedPlaceholder
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("Connecting to library")
    }

    private var feedPlaceholder: some View {
        VStack(alignment: .leading, spacing: 16) {
            RoundedRectangle(cornerRadius: 9).fill(ivory.opacity(0.055)).aspectRatio(1, contentMode: .fit)
            ForEach([0.58, 0.35, 0.8], id: \.self) { width in
                GeometryReader { box in
                    Capsule().fill(ivory.opacity(0.08)).frame(width: box.size.width * width, height: 12)
                }.frame(height: 16)
            }
        }
    }

    private func advance(_ tail: ListenerPage) {
        guard player.page?.id == tail.id, player.phase == .results, !queryChanged,
              restore == nil, canBrowse(tail) else { return }
        let key = source
        Task { await player.load(.next(tail), source: key, displayed: tail.id) }
    }

    private var availableLists: Bool {
        player.connected && source == displayedSource && book.matches(player.pages.last)
    }

    private func present(_ action: PlaylistSheet.Action) {
        guard availableLists, !replacing else { return }
        focused = false
        added = nil
        if listRows.isEmpty {
            listRows = Dictionary(tracks.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
        sheet = PlaylistSheet(source: source, action: action)
    }

    @ViewBuilder private func cover(_ list: VisitPlaylists.Playlist) -> some View {
        if let (row, card) = firstCover(list) {
            SelectedSleeve(row: row, image: nil, preview: card.cover)
                .clipShape(RoundedRectangle(cornerRadius: 9)).accessibilityHidden(true)
        } else {
            PlaylistCover(sleeves: illustrations(list))
        }
    }

    private func firstCover(_ list: VisitPlaylists.Playlist) -> (GalleryTrack, ShelfDisplay.Entry)? {
        guard display != nil || !player.projectedVisits.isEmpty else { return nil }
        for entry in list.entries {
            if let row = listRows[entry.key], let card = preview(row), card.image != nil {
                return (row, card)
            }
        }
        return nil
    }

    private func illustrations(_ list: VisitPlaylists.Playlist) -> [UInt32] {
        var seeds = [UInt32]()
        for entry in list.entries {
            if let seed = listRows[entry.key]?.sleeve, !seeds.contains(seed) { seeds.append(seed) }
            if seeds.count == 4 { break }
        }
        return seeds
    }

    private func summary(_ list: VisitPlaylists.Playlist, adding: Bool = false) -> some View {
        HStack(spacing: 15) {
            cover(list).frame(width: 68, height: 68)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: list.name).font(.system(.title3, design: .serif, weight: .semibold)).foregroundStyle(ivory)
                Text(count(list)).font(.subheadline).foregroundStyle(mist)
            }.multilineTextAlignment(.leading)
            Spacer()
            Image(systemName: adding ? "plus" : "chevron.forward").font(.footnote).foregroundStyle(mist)
        }.padding(.vertical, 10).contentShape(Rectangle())
    }

    private func count(_ list: VisitPlaylists.Playlist) -> String {
        list.entries.count == 1 ? "1 track" : "\(list.entries.count) tracks"
    }

    private var playlistSamples: [UInt32] {
        var samples = [UInt32]()
        for track in tracks {
            if !samples.contains(track.sleeve) { samples.append(track.sleeve) }
            if samples.count == 3 { break }
        }
        return samples
    }

    private var loadMore: (() -> Void)? {
        guard let tail = player.pages.last, canBrowse(tail), player.stream == nil,
              player.phase == .results, !queryChanged, !replacing else { return nil }
        return { advance(tail) }
    }

    @ViewBuilder private func playlistDetail(_ list: VisitPlaylists.Playlist) -> some View {
        HStack(spacing: 16) {
            if !type.isAccessibilitySize { cover(list).frame(width: 90, height: 90) }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: list.name).font(.system(.title, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(count(list)).font(.subheadline).foregroundStyle(mist)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 10)
        Button { present(.addTo(list.id)) } label: {
            Label("Add tracks", systemImage: "plus").frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(tint).accessibilityIdentifier("listener.addTracks")
        if list.entries.contains(where: { listRows[$0.key] == nil }) {
            Text("Some tracks are outside the loaded results. Search in Tracks to find them.")
                .font(.callout).foregroundStyle(mist)
            if let loadMore { Button("Load more tracks", action: loadMore).frame(minHeight: 44) }
        }
        ForEach(Array(list.entries.enumerated()), id: \.element.id) { index, entry in
            if let track = listRows[entry.key] {
                recording(track, detail: true, entry: entry, number: index + 1)
            } else {
                Text("\(index + 1)  Outside loaded results").font(.subheadline)
                    .foregroundStyle(mist).frame(minHeight: 56)
            }
        }
    }

    @ViewBuilder private var playlistContent: some View {
        if book.lists.isEmpty {
            if !type.isAccessibilitySize {
                HStack(spacing: -15) {
                    ForEach(Array(playlistSamples.enumerated()), id: \.offset) { i, seed in
                        Sleeve(seed: seed).clipShape(RoundedRectangle(cornerRadius: 8))
                            .shadow(color: .black.opacity(0.36), radius: 6, y: 3)
                            .rotationEffect(.degrees(Double(i - 1) * 7))
                    }
                }.frame(maxWidth: 390).padding(.horizontal, 16)
                    .padding(.vertical, 24).accessibilityHidden(true)
            }
            Text("Your playlists").font(.system(.title, design: .serif, weight: .semibold))
                .padding(.top, 20).accessibilityAddTraits(.isHeader)
        }
        Text("Playlists last until you leave this library.").font(.callout).foregroundStyle(mist)
            .padding(.vertical, 8)
        Button { present(.create(nil)) } label: {
            Label("New playlist", systemImage: "plus").frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(tint).accessibilityIdentifier("listener.newList")
        ForEach(book.lists) { list in
            let item = hint(.playlist(list.id))
            Button { open(item) } label: { summary(list) }
                .buttonStyle(TrackStyle()).accessibilityIdentifier("listener.list")
        }
    }

    private func add(_ row: GalleryTrack, to target: UUID) {
        guard availableLists, !replacing, let current = listRows[row.key], current.id == row.id,
              let id = book.add(current, to: target) else { return }
        guard let list = book.lists.first else { return }
        let message = "Added “\(row.title)” to \(list.name) at position \(list.entries.count)"
        added = (target, id, message)
        AccessibilityNotification.Announcement(message).post()
    }

    private func addAction(_ row: GalleryTrack) {
        present(book.lists.isEmpty ? .create(row) : .chooseList(row))
    }

    @ViewBuilder private func playlistSheet(_ item: PlaylistSheet) -> some View {
        if availableLists, item.source == source {
            NavigationStack {
                switch item.action {
                case .edit(let id):
                    if let list = book.lists.first(where: { $0.id == id }) {
                        PlaylistEditor(book: $book, rows: listRows, existing: true, draft: list) { updated in
                            guard availableLists, source == item.source else { return }
                            book.save(updated)
                            sheet = nil
                        }
                    }
                case .create(let track):
                    PlaylistEditor(book: $book, rows: listRows, existing: false, draft: .init(name: "")) { list in
                        guard availableLists, source == item.source else { return }
                        book.save(list)
                        if let track {
                            add(track, to: list.id)
                            sheet = nil
                        } else {
                            open(hint(.playlist(list.id)))
                            present(.addTo(list.id))
                        }
                    }
                case .chooseList(let track):
                    List {
                        Text(verbatim: track.title).font(.headline)
                        ForEach(book.lists) { list in
                            Button {
                                add(track, to: list.id)
                                sheet = nil
                            } label: { summary(list, adding: true) }.accessibilityIdentifier("listener.targetList")
                        }
                        Button { present(.create(track)) } label: { Label("New playlist", systemImage: "plus") }
                    }.navigationTitle("Add to playlist").toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sheet = nil } }
                    }
                case .addTo(let id):
                    PlaylistPicker(tracks: tracks, selected: book.lists.first { $0.id == id },
                                   preview: preview, add: { add($0, to: id) }, more: loadMore)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if added?.list == id { addition }
                        }
                }
            }.preferredColorScheme(.dark).tint(tint)
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 460)
            #endif
        }
    }

    private var additionIndex: Int? {
        guard let added, availableLists,
              let list = book.lists.first(where: { $0.id == added.list }) else { return nil }
        return list.entries.firstIndex(where: { $0.id == added.entry })
    }

    @ViewBuilder private var addition: some View {
        if let added, let index = additionIndex {
            let inline = expanded && sheet == nil
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    if !inline { Text(verbatim: added.name).lineLimit(1).fixedSize() }
                    Text("Added at \(index + 1)").lineLimit(1).fixedSize()
                    Image(systemName: "checkmark")
                }.frame(minWidth: 44, minHeight: 44)
                    .contentShape(.accessibility, Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel(Text(verbatim: added.name))
                    .accessibilityIdentifier("listener.added")
                if !inline { Spacer(minLength: 0) }
                Button {
                    if var list = book.lists.first(where: { $0.id == added.list }) {
                        list.entries.removeAll { $0.id == added.entry }
                        book.save(list)
                    }
                    self.added = nil
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Undo").lineLimit(1).fixedSize()
                        Image(systemName: "arrow.uturn.backward")
                    }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.foregroundStyle(tint).layoutPriority(1).accessibilityLabel("Undo")
                    .accessibilityIdentifier("listener.undoAdd")
            }.font(.subheadline.weight(.semibold)).padding(.horizontal, inline ? 0 : 18)
                .background(midnight).overlay(alignment: .top) { if !inline { Divider() } }
                .task(id: added.entry) {
                    guard sheet == nil else { return }
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    if self.added?.entry == added.entry { self.added = nil }
                }
        }
    }

    @ViewBuilder private var content: some View {
        switch layout {
        case .feed:
            ForEach(results.groups) { group in release(group, artist: false) }
        case .playlists:
            if searching {
                ForEach(tracks, id: \.order) { row in recording(row, detail: true) }
            } else if availableLists { playlistContent }
        case .tracks:
            ForEach(tracks, id: \.order) { row in
                recording(row, detail: true)
                    .onGeometryChange(for: Bool.self) { area in
                        GalleryViewport.contains(area.size.height, in: area.bounds(of: .scrollView(axis: .vertical)))
                    } action: { visible in
                        viewport.update(row.id, visible: visible)
                    }
                    .onChange(of: row.id) { old, id in viewport.replace(old, with: id) }
                    .onDisappear { viewport.update(row.id, visible: false) }
            }
        case .artists:
            ForEach(results.groups) { group in
                let item = hint(.group(group.key))
                let sleeve = artwork(group.lead, group: group)
                Button { open(item) } label: {
                    HStack(spacing: 14) {
                        art(group.lead, sleeve: sleeve).frame(width: 64)
                        Text(verbatim: group.lead.artist.isEmpty ? "Unknown artist" : group.lead.artist)
                            .font(.headline).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.forward").foregroundStyle(mist)
                    }.padding(.vertical, 8).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("listener.artist." + String(group.id))
                    .accessibilityValue(Text(verbatim: sleeve.description))
            }
        case .albums, .matrix:
            LazyVGrid(columns: sleeveColumns, alignment: .leading, spacing: 20) {
                ForEach(results.groups) { group in
                    let current = player.stream.map { stream in
                        group.tracks.contains { $0.id == stream.recording.row.id }
                    } ?? false
                    let item = hint(.group(group.key))
                    let sleeve = artwork(group.lead, group: group)
                    Button { open(item) } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            art(group.lead, sleeve: sleeve, thumbnail: !type.isAccessibilitySize).overlay(alignment: .bottomTrailing) {
                                if current && layout == .matrix && !type.isAccessibilitySize {
                                    Image(systemName: "waveform").font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(ivory).padding(6)
                                        .background(midnight, in: RoundedRectangle(cornerRadius: 8))
                                        .padding(5).accessibilityHidden(true)
                                }
                            }
                            if layout == .albums || type.isAccessibilitySize {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    credits(group.lead)
                                    if current { Image(systemName: "waveform").foregroundStyle(tint) }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: albumName(group.lead) + ", " + group.lead.artist))
                        .accessibilityValue(Text(verbatim: sleeve.label(current: current)))
                        .accessibilityIdentifier((layout == .matrix ? "listener.tile." : "listener.album.") + String(group.id))
                }
                if let page = fillingGrid {
                    pendingSleeves(from: results.groups.count, loading: page)
                }
            }
        }
    }

    private func shelfCovers(_ row: GalleryTrack, group: GalleryGroup?) -> [ShelfDisplay.Cover] {
        guard let group, case .album = group.key else {
            return preview(row)?.cover.map { [$0] } ?? []
        }
        guard player.connected, displayedSource == source, !replacing,
              results.current(player.pages, includingAppend: true) else { return [] }
        for member in group.tracks {
            if let approved = player.projectedVisits[member.id]?.projectedCover(group.tracks) {
                return [approved]
            }
        }
        if group.tracks.count == 1 {
            return display?.entry(for: row, source: source)?.cover.map { [$0] } ?? []
        }
        return display?.editionCovers(for: group.tracks, source: source) ?? []
    }

    private func artwork(_ row: GalleryTrack, group: GalleryGroup? = nil) -> GallerySleeve {
        // A refresh can retire a visit just before the new front is decoded.
        // Keep the placeholder neutral during that handoff.
        let opening = openingCover.map { key in
            row.key == key || group?.tracks.contains { $0.key == key } == true
        } ?? false
        return GallerySleeve(row: row, group: group,
                             playing: replacing ? outgoing?.track.id : player.stream?.recording.row.id,
                             front: activeFront, switching: replacing || decodingCover,
                             opening: opening && player.stream == nil, covers: shelfCovers(row, group: group))
    }

    @ViewBuilder private func art(_ row: GalleryTrack, sleeve: GallerySleeve, thumbnail: Bool = false) -> some View {
        if sleeve.changing {
            ChangingSleeve()
        } else if sleeve.covers.count > 1 {
            EditionSleeves(covers: sleeve.covers)
        } else {
            SelectedSleeve(row: row, image: sleeve.front, preview: sleeve.covers.first, tiles: thumbnail ? tiles : nil)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func albumName(_ row: GalleryTrack) -> String { row.album.isEmpty ? row.title : row.album }

    private func credits(_ row: GalleryTrack) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: albumName(row)).font(.headline)
            if !row.artist.isEmpty { Text(verbatim: row.artist).font(.subheadline).foregroundStyle(mist) }
        }.multilineTextAlignment(.leading)
    }

    private func release(_ group: GalleryGroup, artist: Bool) -> some View {
        let lead = group.lead
        return VStack(alignment: .leading, spacing: 0) {
            art(lead, sleeve: artwork(lead, group: group)).frame(maxWidth: compactArt ? 190 : 490).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: artist ? (lead.artist.isEmpty ? "Unknown artist" : lead.artist) : albumName(lead))
                .font(.system(.title, design: .serif, weight: .semibold)).padding(.top, 13)
                .accessibilityAddTraits(.isHeader)
            if !artist && !lead.artist.isEmpty {
                Text(verbatim: lead.artist).font(.subheadline.weight(.medium)).foregroundStyle(tint).padding(.top, 3)
            }
            if !artist, preview(lead)?.hasOriginalRows != true {
                ReleaseSlot(entry: preview(lead), track: lead, recording: group.tracks.count > 1 ? lead.title : nil,
                            multipleEditions: shelfCovers(lead, group: group).count > 1,
                            holding: !expanded && (openingCover != nil || replacing))
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(group.tracks, id: \.order) { row in
                    if layout == .feed {
                        recording(row, detail: artist)
                    } else {
                        recording(row, detail: artist)
                            .id(row.order)
                            .onGeometryChange(for: Bool.self) { rect in
                                guard let view = rect.bounds(of: .scrollView(axis: .vertical)) else { return false }
                                return view.minY >= 0 && view.minY < rect.size.height
                            } action: { atTop in
                                if atTop && selectedGroup == group.key { detailTrack = row.order }
                            }
                    }
                }
            }
        }.frame(maxWidth: 490).frame(maxWidth: .infinity).padding(.bottom, 28)
    }

    private func steps(for stream: ListenerStream) -> GallerySteps? {
        guard switchTrack != nil, displayedSource == source else { return nil }
        if let entry = book.playing {
            var actions = GallerySteps()
            guard availableLists else { return actions }
            let key = source
            let current = stream.recording.row.id
            func step(_ forward: Bool) -> (() -> Void)? {
                guard let next = book.neighbor(of: entry, forward: forward, rows: listRows),
                      let row = listRows[next.key] else { return nil }
                return {
                    guard source == key, playing?.id == current, book.playing == entry,
                          book.neighbor(of: entry, forward: forward, rows: listRows)?.id == next.id else { return }
                    replace(with: row.id, source: key, current: current, entry: next.id)
                }
            }
            actions.previous = step(false)
            actions.next = step(true)
            actions.continuing = book.continuing(player.phase, hasNext: actions.next != nil)
            return actions
        }
        let sequence: [GalleryTrack]
        if localSearch && showingMatches { sequence = loadedMatches }
        else if let selectedGroup {
            sequence = results.detail(selectedGroup, source: source)?.tracks ?? []
        } else { sequence = tracks }
        let id = stream.recording.row.id
        guard let index = sequence.firstIndex(where: { $0.id == id }) else { return GallerySteps() }
        let key = source
        var actions = GallerySteps()
        if let previous = sequence[..<index].last(where: { $0.playable }) {
            actions.previous = { replace(with: previous.id, source: key, current: id) }
        }
        if let next = sequence[(index + 1)...].first(where: { $0.playable }) {
            actions.next = { replace(with: next.id, source: key, current: id) }
        } else if !sorted, !localSearch, selectedGroup == nil, nextBatch != nil,
                  let tail = player.pages.last, tail.hasNext, tail.number < 66 {
            actions.next = { replace(with: nil, source: key, current: id) }
        }
        return actions
    }

    private func replace(with target: UUID?, source key: UUID, current id: UUID, entry: UUID? = nil) {
        guard !replacing, source == key, let playing, playing.id == id,
              let format = player.stream?.format else { return }
        if target == id {
            book.playing = entry
            player.seek(0, selection: id)
            if player.phase == .paused { player.play() }
            return
        }
        // Publish the next occurrence only with its verified stream. Keep the
        // outgoing title, position and time together through the whole change.
        outgoing = Outgoing(source: key, track: playing, format: format, elapsed: player.position,
                            position: book.position, next: entry)
        Task {
            guard source == key else { return }
            if let target { await switchTrack?(target, key, id) }
            else { await nextBatch?(key, id) }
            // On success the stream change observer clears the transition.
            // A refused switch or an exhausted search has no new stream event.
            guard source == key else { return }
            if player.stream == nil || player.stream?.recording.row.id == id {
                if player.stream == nil { book.playing = nil }
                outgoing = nil
                if player.stream == nil {
                    expanded = false
                    localSearch = false
                    input.text = query
                    searching = !query.isEmpty
                }
            }
        }
    }

    private func visible(_ request: GalleryQuery?) -> Bool {
        guard let request else { return !showingMatches }
        guard let current = liveQuery else { return false }
        return results.canShow(request, for: current)
    }

    private func recording(_ row: GalleryTrack, detail: Bool,
                           entry: VisitPlaylists.Entry? = nil, number: Int? = nil,
                           request: GalleryQuery? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            recordingControl(row, detail: detail, entry: entry, number: number, request: request)
            if visible(request), let value = preview(row), value.hasOriginalRows {
                ReleaseDetails(entry: value, track: row, recording: row.title)
                    .accessibilityElement(children: .contain)
                    .accessibilityHidden(expanded)
                    .padding(.bottom, 6)
            }
        }
    }

    private func recordingControl(_ row: GalleryTrack, detail: Bool,
                           entry: VisitPlaylists.Entry? = nil, number: Int? = nil,
                           request: GalleryQuery? = nil) -> some View {
        let current = playing?.id == row.id && (entry == nil || entry?.id == book.playing)
        let sleeve = detail ? artwork(row) : nil
        let key = source
        return Button {
            guard source == key, !replacing, visible(request) else { return }
            if let entry {
                guard availableLists, listRows[entry.key]?.id == row.id,
                      book.lists.contains(where: { $0.entries.contains { $0.id == entry.id } }) else { return }
            }
            focused = false
            if current { showPlayer(); return }
            if let previous = player.stream?.recording.row.id {
                replace(with: row.id, source: key, current: previous, entry: entry?.id)
            } else {
                Task {
                    guard key == source, player.stream == nil, !replacing, visible(request),
                          player.phase == .results || player.phase == .browsing else { return }
                    await player.chooseVisible(row.id, source: key) {
                        book.playing = entry?.id
                        openingCover = preview(row)?.image == nil ? nil : row.key
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                if number == nil, !detail, row.playable, !current, visible(request) {
                    Image(systemName: "play.fill").font(.footnote)
                        .foregroundStyle(tint).accessibilityHidden(true)
                }
                if let number {
                    Text(String(number)).font(.footnote.monospacedDigit()).foregroundStyle(current ? tint : mist)
                        .frame(minWidth: 17)
                }
                if let sleeve {
                    art(row, sleeve: sleeve).frame(width: 46).overlay {
                        if current && number != nil && type.isAccessibilitySize {
                            Image(systemName: "waveform").font(.system(size: 18)).padding(6)
                                .foregroundStyle(ivory).background(midnight.opacity(0.85), in: Circle())
                        }
                    }.accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    // Search reserves accent text for completions. Keep the
                    // playing row distinct with its waveform and font weight.
                    Text(verbatim: row.title)
                        .font(.body.weight(current && request != nil ? .semibold : .medium))
                        .foregroundStyle(current && request == nil ? tint : ivory)
                    if detail {
                        Text(verbatim: [row.artist, row.album].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(ivory.opacity(0.82))
                    }
                    if let issue = row.playbackIssue { Text(issue).font(.caption).foregroundStyle(mist) }
                }.multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if current && (number == nil || !type.isAccessibilitySize) {
                    Image(systemName: "waveform").foregroundStyle(tint)
                }
            }.padding(.vertical, 10).frame(minHeight: 49).contentShape(Rectangle())
                .overlay(alignment: .bottom) { Rectangle().fill(mist.opacity(0.22)).frame(height: 0.5) }
        }.buttonStyle(TrackStyle())
            .disabled(!row.playable || (player.stream != nil && !current && switchTrack == nil))
            .contextMenu {
                if row.playable && availableLists { Button("Add to playlist") { addAction(row) } }
            }
            .accessibilityActions {
                if row.playable && availableLists { Button("Add to playlist") { addAction(row) } }
            }
            .accessibilityLabel(Text(verbatim: (number.map { "Track \($0), " } ?? "") +
                (current ? "Now playing " : row.playable ? "Play " : "Unavailable ") +
                [row.title, row.artist, row.album].filter { !$0.isEmpty }.joined(separator: ", ")))
            .accessibilityValue(Text(verbatim: [row.playbackIssue, sleeve?.description]
                .compactMap { $0 }.joined(separator: ". ")))
            .accessibilityIdentifier(number.map { "listener.entry." + String($0) } ??
                ((layout == .tracks ? "listener.track." : "listener.play.") + String(row.order)))
            .accessibilityHidden(expanded)
    }

    // Keep unsupported-format explanations legible when the action is disabled.
    private struct TrackStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.68 : 1)
        }
    }

    private func miniCredits(_ track: GalleryTrack) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: track.title).font(.headline).lineLimit(type.isAccessibilitySize ? 2 : 1)
            if !track.artist.isEmpty {
                Text(verbatim: track.artist).font(.caption).foregroundStyle(mist)
            }
        }.lineLimit(1)
    }

    private func mini(_ stream: ListenerStream, height: CGFloat) -> some View {
        let track = GalleryTrack(stream.recording.row)
        let value = [track.title, track.artist, track.album].filter { !$0.isEmpty }.joined(separator: ", ")
        return HStack {
            Button(action: showPlayer) {
                HStack {
                    art(track, sleeve: artwork(track)).frame(width: 44)
                    miniCredits(track)
                    Spacer()
                }.contentShape(Rectangle())
            }.accessibilityLabel("Show player").accessibilityValue(Text(verbatim: value))
                .accessibilityIdentifier("listener.mini")
                .accessibilityFocused($playerFocus, equals: false)
                #if os(iOS)
                .highPriorityGesture(playerDrag(minimizing: false, height: height))
                #endif
            Button { if player.active { player.pause() } else { player.play() } } label: {
                symbol(player.active ? "pause.fill" : "play.fill")
                    .contentTransition(.identity)
                    .animation(nil, value: player.active)
            }.accessibilityLabel(player.active ? "Pause" : "Play")
            if let returnToResults {
                Button { book.playing = nil; Task { await returnToResults() } } label: { symbol("stop.fill") }
                    .accessibilityLabel("Stop and browse").disabled(player.phase == .preparing)
            }
        }.buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 8)
            .background(ivory.opacity(0.09)).background(midnight)
    }

    private var connectionOptions: some View {
        Section("Connection") {
            if !player.label.isEmpty { Text(verbatim: player.label) }
            if let cancelConnection { Button("Cancel connection") { showingOptions = false; cancelConnection() } }
            else if player.connected { Button("Disconnect") { showingOptions = false; (disconnect ?? player.stop)() } }
            else if let reconnect { Button("Connect") { showingOptions = false; reconnect() } }
            else if let disconnect { Button("Back to library") { showingOptions = false; disconnect() } }
            if forget != nil {
                Button("Forget server", role: .destructive) { pendingForget = true; showingOptions = false }
            }
        }
    }

    private var options: some View {
        NavigationStack {
            Form {
                if type.isAccessibilitySize { connectionOptions }
                Section {
                    if expanded || (openGroup != nil && !localSearch) ||
                        (layout == .playlists && !searching && availableLists && book.selected != nil) {
                        Picker("Library view", selection: $layout) {
                            ForEach(GalleryLayout.allCases) { item in Text(item.rawValue).tag(item) }
                        }
                    }
                    Toggle("Compact sleeves", isOn: $compactArt)
                    Toggle("Playable tracks only", isOn: $playableOnly)
                    Toggle("Sort loaded tracks A–Z", isOn: $sorted)
                    Button(PlaybackJournal.shared.mode == .recording ? "Settings · Recording" : "Settings") {
                        showingIcons = true
                    }
                } header: {
                    Text("Library")
                } footer: {
                    if display == nil {
                        Text("The playing track can show its embedded cover. Other sleeves use MPX illustrations.")
                    } else {
                        Text("Covers come from approved library previews or the playing track. The MPX signature marks illustrations.")
                    }
                }
                if !type.isAccessibilitySize { connectionOptions }
            }.safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    Text("Library options").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { showingOptions = false } label: {
                        Text("Done").font(.headline).padding(.horizontal, 8)
                            .frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(tint).fixedSize()
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 4)
                    .background(.regularMaterial)
            }
                .sheet(isPresented: $showingIcons) {
                    AppSettings(icons: player.stream == nil ? IconSystem.device : nil, playing: player.active)
                }
        }.preferredColorScheme(.dark).tint(tint)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }
}

private struct GallerySteps {
    var continuing = false
    var previous: (() -> Void)?
    var next: (() -> Void)?
}

private struct ChangingSleeve: View {
    var body: some View {
        // A scrolled release may expose only one edge of the sleeve. Keep
        // neutral grooves visible there without retaining any previous art.
        Canvas(opaque: true) { context, size in
            let frame = CGRect(origin: .zero, size: size)
            context.fill(Path(frame), with: .color(midnight))
            context.fill(Path(frame), with: .linearGradient(
                Gradient(colors: [mist.opacity(0.23), mist.opacity(0.04), mist.opacity(0.25)]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)))
            let spacing = max(5, size.width / 21)
            for radius in stride(from: max(15, size.width * 0.15), to: size.width * 0.72, by: spacing) {
                let circle = CGRect(x: frame.midX - radius, y: frame.midY - radius,
                                    width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: circle), with: .color(mist.opacity(0.4)), lineWidth: 1)
            }
        }
        .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay {
            Image(systemName: "music.note").font(.system(size: 22, weight: .medium))
                .foregroundStyle(mist)
        }.accessibilityHidden(true)
    }
}

private struct ChangingTrack: View {
    @ViewState private var visible = false
    var body: some View {
        Text("Changing track").lineLimit(1).minimumScaleFactor(0.75).opacity(visible ? 1 : 0)
            .task {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                visible = true
            }
    }
}

// Revalidating a page retires its display visit before the player opens.
// Preserve only the previous height so the tapped row stays under the finger.
private struct ReleaseSlot: View {
    let entry: ShelfDisplay.Entry?
    let track: GalleryTrack
    let recording: String?
    let multipleEditions: Bool
    let holding: Bool
    @ViewState private var height: CGFloat = 0

    var body: some View {
        Group {
            if let entry, !entry.release.isEmpty || !entry.originals(for: track).isEmpty ||
                    !entry.credits.isEmpty || entry.hasOriginalRows {
                ReleaseDetails(entry: entry, track: track, recording: recording, multipleEditions: multipleEditions)
                    .padding(.top, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            } else if holding && height > 0 {
                Canvas { context, size in
                    let lines = min(6, max(1, Int(size.height / 32)))
                    let spacing = size.height / CGFloat(lines)
                    for line in 0..<lines {
                        let width = size.width * (line.isMultiple(of: 2) ? 0.46 : 0.3)
                        let rect = CGRect(x: 0, y: (CGFloat(line) + 0.5) * spacing - 3,
                                          width: width, height: 6)
                        context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(mist.opacity(0.22)))
                    }
                }.frame(height: height).accessibilityHidden(true).allowsHitTesting(false)
            }
        }.onChange(of: holding || entry != nil) {
            if !holding && entry == nil { height = 0 }
        }
    }
}

// The anchor is local to one disclosure and contains no visit data.
private struct CreditAnchor: EnvironmentKey {
    static let defaultValue: Binding<UUID?>? = nil
}

private extension EnvironmentValues {
    var creditAnchor: Binding<UUID?>? {
        get { self[CreditAnchor.self] }
        set { self[CreditAnchor.self] = newValue }
    }
}

private struct CreditReader: ViewModifier {
    @ViewState private var anchor: UUID?

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.environment(\.creditAnchor, $anchor)
                .onChange(of: anchor) {
                    if let anchor {
                        proxy.scrollTo(anchor, anchor: .top)
                        self.anchor = nil
                    }
                }
        }
    }
}

private extension ShelfDisplay.Entry {
    var hasOriginalRows: Bool { native.contains { !$0.values.isEmpty } }
}

private struct ReleaseDetails: View {
    @ViewState private var heading = UUID()
    @Environment(\.creditAnchor) private var anchor
    @Environment(\.dynamicTypeSize) private var type
    let entry: ShelfDisplay.Entry
    let track: GalleryTrack
    var recording: String?
    var multipleEditions = false
    @ViewState private var expanded = false

    @ViewState private var returning = false
    @ScaledMetric(relativeTo: .body) private var minimumValueHeight: CGFloat = 10

    // One header follows the open recording, including the boundary between
    // two long fields. Keep the heading in the document as the return target.
    private struct OriginalBounds: PreferenceKey {
        struct Field {
            let key: String
            var frame: Anchor<CGRect>
            let caption: Anchor<CGRect>
        }
        static var defaultValue: [Field] { [] }
        static func reduce(value: inout [Field], nextValue: () -> [Field]) {
            value.append(contentsOf: nextValue())
        }
    }

    @ViewBuilder private func readingContext(_ fields: [OriginalBounds.Field]) -> some View {
        if let recording, anchor != nil, expanded, let first = fields.first, let last = fields.last {
            GeometryReader { region in
                if let viewport = region.bounds(of: .scrollView(axis: .vertical)),
                   viewport.minY >= region[first.frame].minY,
                   viewport.minY + 68 < region[last.frame].maxY,
                   let field = fields.first(where: { region[$0.frame].maxY > viewport.minY + 44 }) {
                    let name = sourceName(field.key)
                    let title = region[field.caption]
                    let edge = viewport.minY + 44
                    // A sliver of the last line can outlive every visible glyph.
                    // Keep the recording alone until another caption crosses.
                    let showField = title.minY < edge && region[field.frame].maxY - edge >= minimumValueHeight
                    // Hand the caption to the control when it reaches its lower edge.
                    // Mask only the rest of the same inline heading during the crossing.
                    if title.minY < edge && title.maxY > edge {
                        midnight.frame(width: region.size.width, height: title.maxY - edge)
                            .offset(y: edge)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Button {
                        returning = true
                        anchor?.wrappedValue = heading
                    } label: {
                        HStack(spacing: 8) {
                            Text(verbatim: recording).lineLimit(1)
                            if showField {
                                Text(verbatim: name)
                                    .fontWeight(.semibold).lineLimit(1)
                                    .foregroundStyle(mist)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up").accessibilityHidden(true)
                        }
                        .font(.caption)
                        .frame(minHeight: 44).contentShape(Rectangle())
                        .foregroundStyle(ivory).background(midnight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: showField
                        ? "Collapse original details for “\(recording)”, \(name)"
                        : "Collapse original details for “\(recording)”"))
                    .accessibilityIdentifier("listener.collapseOriginal")
                    .offset(y: viewport.minY)
                }
            }
        }
    }

    private var originalRows: [NativeTag] {
        // Put the shorter credit and release information before potentially
        // long titles. Preserve every spelling and order within each field.
        let tags = entry.native.filter { !$0.values.isEmpty }
        let credits = ["composer", "performer", "arranger", "version"]
        let titles = ["title", "album"]
        return tags.filter { credits.contains($0.key) }
             + tags.filter { !credits.contains($0.key) && !titles.contains($0.key) }
             + tags.filter { titles.contains($0.key) }
    }

    private func sourceName(_ key: String) -> String {
        switch key {
        case "title": "Recording title"
        case "album": "Album"
        case "artist": "Artist"
        case "albumartist": "Album artist"
        case "album_artist": "Album artist · underscored field"
        case "album artist": "Album artist · spaced field"
        case "performer": "Performer"
        case "composer": "Composer"
        case "arranger": "Arranger"
        case "edition": "Edition"
        case "version": "Version"
        case "date": "Release date"
        case "originaldate": "Original release date"
        case "originalyear": "Original release year"
        case "year": "Release year"
        case "discnumber": "Disc number"
        case "disc": "Disc"
        case "tracknumber": "Track number"
        case "track": "Track"
        case "catalognumber": "Catalog number"
        case "catalog_number": "Catalog number · underscored field"
        case "catalog number": "Catalog number · spaced field"
        case "media": "Medium"
        default: key
        }
    }

    private func role(_ role: ShelfDisplay.Credit.Role) -> String {
        switch role {
        case .artist: "Artist"
        case .albumArtist: "Album artist"
        case .performer: "Performer"
        case .composer: "Composer"
        case .arranger: "Arranger"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let originals = entry.originals(for: track)
            if multipleEditions, let recording, !entry.release.isEmpty || !originals.isEmpty {
                Text(verbatim: "Details for “\(recording)”")
                    .font(.subheadline.weight(.medium)).foregroundStyle(ivory)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if !entry.release.isEmpty {
                Text(verbatim: entry.release.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(mist)
            }
            if !originals.isEmpty {
                Text(verbatim: originals.joined(separator: "  ·  "))
                    .font(.subheadline).foregroundStyle(mist)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("listener.originalTags")
            }
            if !entry.credits.isEmpty || !originalRows.isEmpty {
                Button { expanded.toggle() } label: {
                    HStack {
                        Text(verbatim: originalRows.isEmpty
                             ? (recording.map { "Credits for “\($0)”" } ?? "Recording credits")
                             : (recording.map { "Original details for “\($0)”" } ?? "Original details"))
                            .font(originalRows.isEmpty ? .body : .subheadline.weight(.medium))
                            .foregroundStyle(originalRows.isEmpty ? ivory : mist)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption).accessibilityHidden(true)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(ivory)
                    .accessibilityIdentifier("listener.credits")
                    .id(heading)
                    .onGeometryChange(for: Bool.self) { area in
                        guard let view = area.bounds(of: .scrollView(axis: .vertical)) else { return false }
                        return view.minY <= 1 && view.maxY >= area.size.height
                    } action: { visible in
                        if visible && returning { expanded = false }
                    }
                    .onChange(of: expanded) {
                        if expanded && (type.isAccessibilitySize || !originalRows.isEmpty) {
                            anchor?.wrappedValue = heading
                        }
                        returning = false
                    }
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded {
                    if !originalRows.isEmpty {
                        Text("From embedded tags").font(.caption).foregroundStyle(mist)
                    }
                    ForEach(originalRows, id: \.key) { tag in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: sourceName(tag.key))
                                .font(.caption.weight(.semibold)).foregroundStyle(mist)
                                .fixedSize(horizontal: false, vertical: true)
                                .anchorPreference(key: OriginalBounds.self, value: .bounds) {
                                    [OriginalBounds.Field(key: tag.key, frame: $0, caption: $0)]
                                }
                            ForEach(tag.values.indices, id: \.self) { i in
                                Text(verbatim: tag.values[i])
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        // An inset can outlast its last visible value. Keep
                        // the floating title tied to the text itself.
                        .transformAnchorPreference(key: OriginalBounds.self, value: .bounds) { fields, anchor in
                            if let i = fields.firstIndex(where: { $0.key == tag.key }) {
                                fields[i].frame = anchor
                            }
                        }
                        .padding(.vertical, 5)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("listener.original." + tag.key)
                    }
                    ForEach(ShelfDisplay.Credit.Role.allCases, id: \.self) { kind in
                        let names = entry.credits.filter { $0.role == kind }.map(\.label)
                        if !names.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: role(kind)).font(.caption).foregroundStyle(mist)
                                Text(verbatim: names.joined(separator: " · "))
                            }.accessibilityElement(children: .combine)
                        }
                    }
                    if originalRows.isEmpty {
                        Text("From embedded tags").font(.caption).foregroundStyle(mist)
                    }
                    Divider().padding(.vertical, 5)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(OriginalBounds.self) { fields in readingContext(fields) }
    }
}

private struct GalleryTitle: View {
    let track: GalleryTrack
    let artWidth: CGFloat
    let compact: Bool

    let front: CGImage?
    let preview: ShelfDisplay.Entry?
    let changing: Bool

    @ViewBuilder private var artwork: some View {
        if changing { ChangingSleeve() }
        else {
            SelectedSleeve(row: track, image: front, preview: preview?.cover)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var title: some View {
        Text(verbatim: track.title).font(.system(.title, design: .serif, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if compact {
                title
                HStack(alignment: .top, spacing: 14) {
                    artwork.frame(width: min(116, artWidth))
                    VStack(alignment: .leading, spacing: 3) {
                        if !track.artist.isEmpty { Text(verbatim: track.artist).font(.body) }
                        if !track.album.isEmpty { Text(verbatim: track.album).font(.subheadline) }
                    }.foregroundStyle(mist)
                }
            } else {
                artwork.frame(maxWidth: artWidth).frame(maxWidth: .infinity).padding(.vertical, 10)
                VStack(alignment: .leading, spacing: 6) {
                    title
                    Text(verbatim: [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.body).foregroundStyle(mist)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GalleryPlayback: View {
    let player: ListenerPlayer
    let row: GalleryTrack
    let format: Format
    let tint: Color
    let steps: GallerySteps?
    var listPosition: VisitPlaylists.Position?
    var lastPosition: Double?
    var front: CGImage?
    var preview: ShelfDisplay.Entry?
    var decoding = false
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var input = SeekInput()
    @ViewState private var waiting = false
    private var current: Bool { lastPosition == nil && player.stream?.recording.row.id == row.id }
    private var continuing: Bool { steps?.continuing == true }
    private var holding: Bool { continuing || (!current && !waiting && listPosition != nil) }
    private var elapsed: Double { lastPosition ?? input.preview ?? player.position }

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { box in
                let reserve: CGFloat = type.isAccessibilitySize ? 210 : 108
                let width = min(580, max(96, box.size.height - reserve))
                ScrollView {
                    GalleryTitle(track: row, artWidth: width,
                                 compact: type.isAccessibilitySize && box.size.height < 480, front: front,
                                 preview: preview, changing: lastPosition != nil || decoding)
                        .fixedSize(horizontal: false, vertical: true)
                    if let preview, lastPosition == nil { ReleaseDetails(entry: preview, track: row) }
                    if let listPosition, !type.isAccessibilitySize {
                        Text(verbatim: "\(listPosition.name) · \(listPosition.index) of \(listPosition.count)")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(2).font(.subheadline.weight(.medium)).foregroundStyle(tint)
                            .accessibilityIdentifier("listener.playOrder")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(spacing: 0) {
                    Slider(value: Binding(get: { elapsed }, set: { seek(.value($0)) }),
                           in: 0...format.seconds, onEditingChanged: { seek($0 ? .begin : .end) })
                        .frame(minHeight: 44).accessibilityLabel("Playback position")
                        .accessibilityIdentifier("listener.position")
                        .accessibilityValue("\(clock(elapsed)) of \(clock(format.seconds))")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: seek(.forward)
                            case .decrement: seek(.backward)
                            @unknown default: break
                            }
                        }
                    HStack {
                        Text(clock(elapsed))
                        Spacer()
                        if current || holding {
                            let status = holding ? "Playing" : player.phase.rawValue
                            if let listPosition, type.isAccessibilitySize {
                                Text("\(listPosition.index) of \(listPosition.count)").foregroundStyle(tint)
                                    .accessibilityLabel(Text(verbatim: "\(status), \(listPosition.name), \(listPosition.index) of \(listPosition.count)"))
                                    .accessibilityIdentifier("listener.playOrder")
                            } else {
                                Text(status).accessibilityIdentifier("listener.status")
                            }
                        } else if !type.isAccessibilitySize {
                            ChangingTrack().accessibilityHidden(true)
                        }
                        Spacer()
                        Text(clock(format.seconds))
                    }.font(.footnote.monospacedDigit()).foregroundStyle(mist)
                }
                HStack(spacing: 28) {
                    if let steps {
                        skip(steps.previous, forward: false)
                    } else if format.seconds > 10 {
                        jump(.backward, symbol: "gobackward.10", label: "Back 10 seconds")
                    }
                    Button {
                        guard current else { return }
                        if player.active { player.pause() } else { player.play() }
                    } label: {
                        ZStack {
                            Circle().fill(tint)
                            if current || !waiting {
                                Image(systemName: player.active || holding ? "pause.fill" : "play.fill")
                                    .contentTransition(.identity)
                                    .animation(nil, value: player.active || holding)
                            } else if reduced {
                                Image(systemName: "hourglass")
                            } else {
                                ProgressView().tint(midnight)
                            }
                        }.frame(width: 68, height: 68)
                            .font(.system(size: 26, weight: .bold)).foregroundStyle(midnight)
                    }.accessibilityLabel(!current ? "Changing track" : player.active ? "Pause" :
                                            player.phase == .ended ? "Replay" : "Play")
                        .accessibilityIdentifier("listener.toggle")
                    if let steps {
                        skip(steps.next, forward: true)
                    } else if format.seconds > 10 {
                        jump(.forward, symbol: "goforward.10", label: "Forward 10 seconds")
                    }
                }.buttonStyle(.plain).frame(maxWidth: .infinity)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        let rate = (Double(format.rate) / 1000).formatted(.number.precision(.fractionLength(0...3)))
                        Text("\(format.bits)-bit PCM · \(rate)\u{00A0}kHz · \(format.channels == 1 ? "Mono" : "Stereo")")
                        // Reserve the output line while the old route is being retired.
                        Text(verbatim: player.route ?? " ").lineLimit(1)
                            .accessibilityHidden(player.route == nil)
                    }.font(.caption).foregroundStyle(mist)
                    Spacer()
                    GalleryRoutePicker().frame(width: 48, height: 48)
                        .accessibilityLabel("AirPlay").accessibilityIdentifier("listener.airplay")
                }
            }.disabled(!current || continuing).allowsHitTesting(current && !continuing)
                .task(id: current) {
                    waiting = false
                    guard !current else { return }
                    do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                    waiting = true
                }
        }.frame(maxWidth: 580).padding(.horizontal, 28).padding(.bottom, 12).frame(maxWidth: .infinity)
    }

    private func skip(_ action: (() -> Void)?, forward: Bool) -> some View {
        Button {
            if current { action?() }
        } label: {
            Image(systemName: forward ? "forward.end.fill" : "backward.end.fill")
                .font(.title2).foregroundStyle(ivory.opacity(action == nil ? 0.35 : 1))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }.disabled(action == nil)
            .accessibilityLabel(forward ? "Next track" : "Previous track")
            .accessibilityIdentifier(forward ? "listener.next" : "listener.previous")
    }

    private func jump(_ action: SeekInput.Action, symbol: String, label: String) -> some View {
        Button { seek(action) } label: {
            Image(systemName: symbol).font(.title2).foregroundStyle(ivory)
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }.accessibilityLabel(Text(verbatim: label))
    }

    private func seek(_ action: SeekInput.Action) {
        guard current else { return }
        switch action {
        case .forward, .backward: player.sample()
        default: break
        }
        if let seconds = input.target(action, occurrence: 1, current: current ? 1 : nil,
                                      position: player.position, lastFrame: format.lastFrameSeconds) {
            player.seek(seconds, selection: row.id)
        }
    }
}

#if os(iOS)
private struct GalleryRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.tintColor = UIColor(ivory)
        picker.prioritizesVideoDevices = false
        return picker
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#elseif os(macOS)
private struct GalleryRoutePicker: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView { AVRoutePickerView(frame: .zero) }
    func updateNSView(_ view: AVRoutePickerView, context: Context) {}
}
#endif
