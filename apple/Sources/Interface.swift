import SwiftUI
import UniformTypeIdentifiers

let ink = Color(red: 0.07, green: 0.09, blue: 0.11)
let paper = Color(red: 1, green: 0.975, blue: 0.93)
let citrus = Color(red: 1, green: 0.73, blue: 0.36)

func clock(_ seconds: Double) -> String {
    String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

private enum Glyph: String {
    case play = "Play", pause = "Pause", next = "Next", add = "Add to queue"
    case up = "Move up", down = "Move down", remove = "Remove", mark = "MPX"

    var image: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 24, y: size.height / 24)
            var path = Path()
            func line(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat, _ v: CGFloat) {
                path.move(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: u, y: v))
            }
            switch self {
            case .play, .next:
                let left: CGFloat = self == .play ? 6 : 3
                line(left, 4, left + 13, 12)
                path.addLine(to: CGPoint(x: left, y: 20))
                path.closeSubpath()
                if self == .next { path.addRect(CGRect(x: 19, y: 4, width: 3, height: 16)) }
            case .pause:
                for x in [5, 14] { path.addRect(CGRect(x: x, y: 4, width: 5, height: 16)) }
            case .mark:
                for (x, h) in [5, 10, 5, 8, 3].enumerated() {
                    line(CGFloat(2 + x * 5), CGFloat(12 - h), CGFloat(2 + x * 5), CGFloat(12 + h))
                }
            case .remove, .add:
                line(5, 12, 19, 12)
                if self == .add { line(12, 5, 12, 19) }
            case .up, .down:
                let y: CGFloat = self == .up ? 8 : 16
                line(5, 24 - y, 12, y)
                path.addLine(to: CGPoint(x: 19, y: 24 - y))
            }
            if [.play, .next, .pause].contains(self) {
                context.fill(path, with: .foreground)
            } else {
                context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
            }
        }.frame(width: 24, height: 24)
    }

    @MainActor func button(_ label: String? = nil, primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            image.frame(width: 44, height: 44)
                .foregroundStyle(primary ? ink : paper)
                .background(primary ? citrus : .clear, in: Circle())
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label ?? rawValue).help(label ?? rawValue)
    }
}

private struct Cover: View {
    let track: Track
    let library: Library
    @ViewState private var artwork: CGImage?

    var body: some View {
        ZStack {
            if let artwork {
                Image(decorative: artwork, scale: 1).resizable().scaledToFill()
            } else {
                // A small original print for untagged copies. The pattern belongs
                // to this copy even when titles or album names collide.
                Canvas { context, size in
                    let w = size.width
                    let seed = track.id.uuid.0
                    let palette = [Color(red: 0.99, green: 0.42, blue: 0.33), citrus,
                                   Color(red: 0.47, green: 0.84, blue: 0.76)]
                    context.fill(Path(CGRect(origin: .zero, size: size)),
                                 with: .color(palette[Int(seed) % 3]))
                    context.translateBy(x: w * 0.5, y: w * 0.5)
                    context.rotate(by: .degrees(Double(seed)))
                    for i in 1...13 {
                        let r = CGFloat(i) * w * 0.045
                        let rect = CGRect(x: w * 0.19 - r, y: -r, width: r * 2, height: r * 2)
                        context.stroke(Path(ellipseIn: rect), with: .color(ink), lineWidth: w * 0.017)
                    }
                    context.fill(Path(ellipseIn: CGRect(x: -w * 0.34, y: -w * 0.1,
                                                         width: w * 0.2, height: w * 0.2)), with: .color(paper))
                }
            }
        }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
            .task(id: track.id) {
                artwork = nil
                let result = await Task.detached(priority: .utility) { [library, track] in
                    library.thumbnail(track.id)
                }.value
                if !Task.isCancelled { artwork = result }
            }
    }
}

// Each slider belongs to a queue occurrence, including consecutive copies
// of the same recording. A drag previews locally and commits at most once.
struct SeekInput {
    enum Action { case begin, value(Double), end, forward, backward }
    private var drag: UInt64?
    private(set) var preview: Double?

    mutating func target(_ action: Action, occurrence: UInt64, current: UInt64?,
                         position: Double, lastFrame: Double) -> Double? {
        guard occurrence == current else {
            if drag == occurrence { self = SeekInput() }
            return nil
        }
        switch action {
        case .begin:
            drag = occurrence
            preview = nil
        case .value(let seconds):
            guard seconds.isFinite else { return nil }
            // A direct adjustment can arrive without a drag lifecycle.
            if drag == nil { return seconds }
            if drag == occurrence { preview = seconds }
        case .end:
            guard drag == occurrence else { return nil }
            defer { self = SeekInput() }
            return preview
        case .forward, .backward:
            guard drag == nil else { return nil }
            let delta: Double
            if case .forward = action { delta = 10 } else { delta = -10 }
            // Exact end is a queue transition during playback.
            return min(lastFrame, max(0, position + delta))
        }
        return nil
    }
}

private struct SeekBar: View {
    let player: Player
    let entry: Entry
    @ViewState private var input = SeekInput()
    @Environment(\.dynamicTypeSize) private var type

    private var elapsed: Double { input.preview ?? player.position }

    private func apply(_ action: SeekInput.Action) {
        let format = entry.track.format
        let last = format.lastFrameSeconds
        if let target = input.target(action, occurrence: entry.id, current: player.current?.id,
                                     position: player.position, lastFrame: last) {
            player.seek(target)
        }
    }

    var body: some View {
        HStack {
            if !type.isAccessibilitySize { Text(clock(elapsed)).accessibilityHidden(true) }
            Slider(value: Binding(get: { elapsed }, set: { apply(.value($0)) }),
                   in: 0...entry.track.format.seconds,
                   onEditingChanged: { apply($0 ? .begin : .end) })
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(clock(elapsed)) of \(clock(entry.track.format.seconds))")
                .accessibilityHint("Adjust in ten-second steps.")
                .accessibilityAdjustableAction { direction in
                    guard player.current?.id == entry.id else { return }
                    player.sample()
                    switch direction {
                    case .increment: apply(.forward)
                    case .decrement: apply(.backward)
                    @unknown default: break
                    }
                }
            if !type.isAccessibilitySize { Text(clock(entry.track.format.seconds)).accessibilityHidden(true) }
        }.font(.caption.monospacedDigit()).tint(citrus)
        if type.isAccessibilitySize {
            Text("\(clock(elapsed)) / \(clock(entry.track.format.seconds))")
                .font(.caption.monospacedDigit()).accessibilityHidden(true)
        }
    }
}

private struct Transport: View {
    let player: Player
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        if let entry = player.current ?? player.entries.first {
            VStack(spacing: 8) {
                let layout = type.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading))
                    : AnyLayout(HStackLayout())
                layout {
                    HStack {
                        Cover(track: entry.track, library: player.library).frame(width: 50, height: 50)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.track.title).font(.headline).lineLimit(type.isAccessibilitySize ? nil : 2)
                            Text(player.status).font(.caption).foregroundStyle(citrus)
                        }
                        Spacer(minLength: 0)
                    }
                    HStack {
                        (player.active ? Glyph.pause : .play).button(primary: true) { player.toggle() }
                            .keyboardShortcut(.return, modifiers: .command)
                        Glyph.next.button { player.next() }.disabled(player.current == nil)
                    }
                }
                if player.current != nil {
                    SeekBar(player: player, entry: entry).id(entry.id)
                }
                if let route = player.route {
                    Text(route).font(.caption).foregroundStyle(paper.opacity(0.8))
                }
            }.padding(16).background(.white.opacity(0.075))
        }
    }
}

// A single sheet owns presentation. Neither the guide nor its dismissal
// needs access to playback, file selection or the user's library.
private enum ShelfSheet: Identifiable {
    case help
    case settings(IconSystem, AppIcon)
    case preview(URL)
    case recording(Track)
    case rename(Track)
    case removal(Track)

    enum ID: Hashable { case help, settings, preview, recording(UUID), rename(UUID), removal(UUID) }
    var id: ID {
        switch self {
        case .help: .help
        case .settings: .settings
        case .preview: .preview
        case .recording(let track): .recording(track.id)
        case .rename(let track): .rename(track.id)
        case .removal(let track): .removal(track.id)
        }
    }
}

// Acquire the shelf only once the sheet appears. Cancelling the picker
// or abandoning presentation leaves the local controls available.
private struct PreviewSelection: View {
    let local: Player
    let url: URL
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: PreviewPlayer?

    var body: some View {
        ZStack {
            if let preview {
                PreviewSheet(player: preview, close: close)
            } else {
                ProgressView("Opening FLAC")
            }
        }
        .task {
            guard !Task.isCancelled, preview == nil else { return }
            guard scene == .active, let current = PreviewPlayer(local) else {
                local.notice = "Pause playback and finish saving before previewing a file."
                dismiss()
                return
            }
            preview = current
            await current.open(url)
        }
        .onDisappear { preview?.end() }
        .onChange(of: scene) { if scene != .active { close() } }
    }

    private func close() {
        preview?.end()
        dismiss()
    }
}

struct PreviewSheet: View {
    let player: PreviewPlayer
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button(action: close) {
                    Text("Close preview").frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(citrus).keyboardShortcut(.cancelAction)
                    .accessibilityHint("Stop playback and return to the library.")
                    .accessibilityIdentifier("preview.close")
                Text("FLAC preview").font(.title.bold()).accessibilityAddTraits(.isHeader)
                if let format = player.format {
                    Text(verbatim: player.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(format.summary).font(.subheadline)
                    Text(player.phase.rawValue).foregroundStyle(citrus)
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: player.position, total: format.seconds).accessibilityHidden(true)
                        Text("\(clock(player.position)) / \(clock(format.seconds))").monospacedDigit()
                            .accessibilityLabel("Elapsed \(clock(player.position)) of \(clock(format.seconds))")
                    }
                    ViewThatFits(in: .horizontal) {
                        if !type.isAccessibilitySize {
                            HStack { transport }.fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading) { transport }
                    }.buttonStyle(.bordered).controlSize(.large)
                    Text("Keep MPX open to listen. This file stays out of your library and queue.")
                        .font(.callout).foregroundStyle(paper.opacity(0.85))
                } else if let failure = player.failure {
                    Text(player.phase.rawValue).font(.headline).foregroundStyle(citrus)
                    Text(failure)
                } else if player.phase != .closed {
                    ProgressView("Opening FLAC")
                }
            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }.foregroundStyle(paper).tint(citrus).background(ink).preferredColorScheme(.dark)
            .accessibilityAction(.escape) { close() }
            .task(id: player.active) {
                while player.active {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    player.sample()
                }
            }
        #if os(macOS)
        .frame(minWidth: 320, idealWidth: 430, minHeight: 360, idealHeight: 460)
        #endif
    }

    @ViewBuilder private var transport: some View {
        Button("Back 10 s") { player.seek(player.position - 10) }
            .accessibilityLabel("Back 10 seconds").accessibilityIdentifier("preview.back")
        Button(player.active ? "Pause" : "Play") {
            if player.active { player.pause() } else { player.play() }
        }.accessibilityIdentifier("preview.toggle")
        Button("Forward 10 s") { player.seek(player.position + 10) }
            .accessibilityLabel("Forward 10 seconds").accessibilityIdentifier("preview.forward")
    }
}

// The draft belongs to this presentation. Dismissing without Apply cannot
// modify the library. A stale sheet cannot overwrite a newer title.
struct SavedTitleEditor: View {
    let player: Player
    let track: Track
    let done: () -> Void
    @ViewState private var draft: String
    @ViewState private var stale = false

    init(player: Player, track: Track, done: @escaping () -> Void) {
        self.player = player
        self.track = track
        self.done = done
        _draft = ViewState(initialValue: track.title)
    }

    var body: some View {
        let title = Track.localTitle(draft)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Rename this copy").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Text("Only this saved copy and its queue entries change. The original file stays the same.")
                TextField("Title on this device", text: $draft)
                    .textFieldStyle(.plain).padding(12)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Title on this device")
                if stale {
                    Text("This copy changed. Cancel and reopen it to edit its current title.")
                } else if title == nil {
                    Text("Enter a title on one line, up to 512 UTF-8 bytes.").foregroundStyle(citrus)
                }
                Button("Apply title") {
                    if player.rename(track, to: draft) { done() }
                    else { stale = true }
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(stale || title == nil || title == track.title)
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                    .frame(minHeight: 44)
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }.background(ink).foregroundStyle(paper).tint(citrus).preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
    }
}

struct RemoveCopyConfirmation: View {
    let player: Player
    let track: Track
    let done: () -> Void
    @ViewState private var failed = false
    @ViewState private var submitted = false

    func cancel() {
        if !submitted { done() }
    }

    var body: some View {
        let count = player.entries.filter { $0.track.id == track.id }.count
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Remove this copy?").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Text(track.title).font(.headline)
                Text("This permanently removes the saved audio and artwork from this device. " +
                     "The original file and other copies stay unchanged.")
                Text("You won’t be able to restore a saved queue that includes this copy.")
                if count != 0 {
                    Text("Queue entries to remove: \(count)")
                    if player.current?.track.id == track.id {
                        Text("Your selection and position will also be cleared.")
                    }
                }
                if failed {
                    Text("Could not confirm this copy. Cancel and check the saved recording and available storage.")
                } else if player.active {
                    Text("Pause playback before removing a copy.")
                } else if player.saveFailed {
                    Text("Save the session before removing a copy.")
                }
                Button("Remove saved copy", role: .destructive) {
                    guard !submitted else { return }
                    submitted = true
                    Task {
                        if await player.removeCopy(track) || player.reopenRequired { done() }
                        else {
                            failed = true
                            submitted = false
                        }
                    }
                }.disabled(!player.canRemoveCopy || failed || submitted).controlSize(.large)
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitted || player.removalBlocked).frame(minHeight: 44)
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }.interactiveDismissDisabled(submitted || player.removalBlocked)
            .background(ink).foregroundStyle(paper).preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }
}

struct SheetTitle: View {
    let title: String
    let done: () -> Void

    var body: some View {
        HStack {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: done) {
                Text("Done").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(citrus).keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 20).padding(.vertical, 8)
        Divider()
    }
}

struct OfflineHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Help") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    topic("Save a copy",
                          "Choose Save WAV offline. Pick files already on this device to avoid a cloud download. " +
                          "MPX leaves the originals unchanged.")
                    topic("Rename a copy",
                          "Open the recording details, choose Rename this copy, then Apply title. " +
                          "Other copies and the original file keep their titles.")
                    topic("Remove a saved copy",
                          "Pause playback, open the recording and choose Remove this copy. " +
                          "Confirm to remove it and all its queue entries. Keep your original file.")
                    topic("What fits",
                          "Use uncompressed PCM WAV, mono or stereo, 16 or 24 bit, 8–192 kHz. " +
                          "Select up to 32 files at once, 512 MiB each. " +
                          "The library holds up to 500 recordings and 2 GiB of audio.")
                    topic("Keep your originals",
                          "Copies and the saved queue are excluded from backup. Removing the app can erase them.")
                    topic("Play or queue",
                          "Play beside a title adds it and starts it. Use + to queue it without starting. " +
                          "Add a song twice to hear it twice.")
                    topic("Save and restore a queue",
                          "Pause, then open Queue. Save Queue keeps one list on this device, including repeats " +
                          "and your selected position. Restore Saved Queue replaces the working queue without playing. " +
                          "Removing or changing a referenced audio file prevents restoration.")
                    topic("Continue listening",
                          "A saved selection reopens paused. Use Play in the player to resume. " +
                          "Choosing a title in Queue starts that entry from the beginning.")
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.foregroundStyle(paper).background(ink).preferredColorScheme(.dark)
            .accessibilityAction(.escape) { dismiss() }
        #if os(macOS)
        .frame(minWidth: 320, idealWidth: 430, minHeight: 400, idealHeight: 620)
        #endif
    }

    private func topic(_ heading: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(heading).font(.headline).foregroundStyle(citrus).accessibilityAddTraits(.isHeader)
            Text(content).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SavedQueueControls: View {
    let player: Player
    @ViewState private var prompt = false
    @ViewState private var action = Player.QueueAction.save
    @ViewState private var token = UUID()
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if player.active { Text("Pause to save or restore a queue.").font(.callout) }
            let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
                AnyLayout(HStackLayout())
            layout {
                Button("Save Queue") { confirm(.save) }.disabled(player.entries.isEmpty)
                Button("Restore Saved Queue") { confirm(.restore) }
            }.buttonStyle(.bordered).controlSize(.large).disabled(!player.canChangeQueue)
        }.padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            .confirmationDialog(action == .save ? "Save this queue?" : "Restore the saved queue?",
                                isPresented: $prompt, titleVisibility: .visible) {
                Button(action == .save ? "Save Queue" : "Restore Saved Queue", role: .destructive) {
                    let request = token, choice = action
                    Task {
                        if choice == .save { _ = await player.saveQueue(request) }
                        else { _ = await player.restoreQueue(request) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if action == .save {
                    Text("This replaces any queue saved on this device. It does not save extra copies of the audio.")
                } else {
                    Text("This replaces the current queue and position. Playback will not start.")
                }
            }
    }

    private func confirm(_ choice: Player.QueueAction) {
        token = player.queueRequest
        action = choice
        prompt = true
    }
}

struct Shelf: View {
    let player: Player
    @ViewState private var query = ""
    @ViewState private var queue = false
    @ViewState private var picking = false
    @ViewState private var pickingFLAC = false
    @ViewState private var sheet: ShelfSheet?
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.scenePhase) private var scene

    private let icons: IconSystem?
    private let connect: (() -> Void)?

    init(player: Player, showQueue: Bool = false, icons: IconSystem? = .device, connect: (() -> Void)? = nil) {
        self.icons = icons
        self.connect = connect
        self.player = player
        self._queue = ViewState(initialValue: showQueue)
    }

    var body: some View {
        Group {
            if dynamicType.isAccessibilitySize {
                // No fixed-height header/footer can displace the whole list.
                ScrollView {
                    header
                    Transport(player: player)
                    rows
                }
                // Keep scrolling text inside the safe area below the status bar.
                .clipped()
            } else {
                VStack(spacing: 0) {
                    header
                    ScrollView { rows }
                    Transport(player: player)
                }
            }
        }.foregroundStyle(paper).tint(citrus).background(ink.ignoresSafeArea()).preferredColorScheme(.dark)
            .disabled(player.editingBlocked)
            .overlay {
                if player.reopenRequired {
                    Text("Could not verify the saved session. Reopen MPX to check this library before making changes.")
                        .padding().background(ink).foregroundStyle(paper)
                } else if player.cleanupRequired {
                    ScrollView {
                        VStack(spacing: 16) {
                            Text("Cleanup incomplete").font(.headline)
                            Text("The queue and library were saved. Check storage and retry removal " +
                                 "of the saved audio or artwork before making more changes.")
                            Button("Retry cleanup") { Task { await player.retryRemoval() } }
                        }.padding()
                    }.background(ink).foregroundStyle(paper)
                } else if let action = player.queueAction {
                    ProgressView(action == .save ? "Checking and saving queue…" : "Checking saved queue…")
                        .padding().background(ink).foregroundStyle(paper)
                } else if player.removalBlocked {
                    ProgressView("Removing copy…")
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.wav], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await player.add(urls) }
                case .failure: player.notice = "File selection unavailable."
                }
            }
            .sheet(item: $sheet) { panel in
                switch panel {
                case .help: OfflineHelp()
                case .settings(let icons, let used): AppSettings(icons: icons, used: used)
                case .preview(let url): PreviewSelection(local: player, url: url)
                case .recording(let track): details(track)
                case .rename(let track): SavedTitleEditor(player: player, track: track) { sheet = nil }
                case .removal(let track): RemoveCopyConfirmation(player: player, track: track) { sheet = nil }
                }
            }
            .task {
                var ticks = 0
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    if player.active {
                        player.sample()
                        ticks += 1
                        if ticks == 20 { player.checkpoint(); ticks = 0 }
                    }
                }
            }
            .onChange(of: scene) { if scene != .active { player.sample(); player.checkpoint() } }
    }

    private var source: some View {
        let paused = mpx_stream_flac_available() ? "Pause to preview or connect" : "Pause to connect"
        return Text(player.active ? paused : player.canChangeQueue ? "On this device" : "Finish saving first")
            .font(.subheadline).foregroundStyle(paper.opacity(0.85))
    }

    private func connectButton(_ connect: @escaping () -> Void) -> some View {
        Button(action: connect) {
            Text("Connect").font(.headline).foregroundStyle(citrus)
                .padding(.horizontal, 16).frame(minHeight: 44)
                .background(citrus.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .disabled(!player.canChangeQueue || scene != .active)
            .accessibilityHint("Choose a server for one listening session.")
            .accessibilityIdentifier("listener.open")
    }

    private var previewButton: some View {
        Button { pickingFLAC = true } label: {
            Text("Preview FLAC").font(.headline).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(citrus)
            .disabled(!player.canChangeQueue || scene != .active)
            .accessibilityHint("Choose one local file to play without saving a copy.")
            .accessibilityIdentifier("preview.open")
    }

    @ViewBuilder private func sourceControls(_ connect: @escaping () -> Void) -> some View {
        if mpx_stream_flac_available(), let flac = UTType(filenameExtension: "flac", conformingTo: .audio) {
            ViewThatFits(in: .horizontal) {
                HStack { source; Spacer(minLength: 8); previewButton; connectButton(connect) }
                VStack(alignment: .leading) {
                    source
                    HStack { previewButton; Spacer(minLength: 8); connectButton(connect) }
                }
                VStack(alignment: .leading) { source; previewButton; connectButton(connect) }
            }
            .fileImporter(isPresented: $pickingFLAC, allowedContentTypes: [flac]) { result in
                switch result {
                case .success(let url):
                    guard scene == .active, sheet == nil else { return }
                    sheet = .preview(url)
                case .failure: player.notice = "File selection unavailable."
                }
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack { source; Spacer(minLength: 8); connectButton(connect) }
                VStack(alignment: .leading) { source; connectButton(connect) }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack { brand; Spacer(); picker }
                VStack(alignment: .leading) { brand; picker }
            }
            ViewThatFits(in: .horizontal) {
                if !dynamicType.isAccessibilitySize {
                    HStack(spacing: 16) { sections; Spacer(minLength: 0); settings; help }
                }
                VStack(alignment: .leading) { sections; settings; help }
            }
            if let connect { sourceControls(connect) }
            if player.saveFailed {
                Text("Changes are in memory only. Free space to save this session.")
                Button("Retry save") { player.checkpoint() }.disabled(player.writing)
            }
            if let notice = player.notice {
                HStack {
                    Text(notice).font(.callout)
                    Spacer()
                    Button("Dismiss") { player.notice = nil }
                }
            }
            if !queue && !player.tracks.isEmpty {
                let hint = "Search titles, artists, albums"
                TextField(hint, text: $query, prompt: Text(hint).foregroundStyle(paper.opacity(0.75)))
                    .textFieldStyle(.plain).padding(12).background(.white.opacity(0.08),
                                                                in: RoundedRectangle(cornerRadius: 10))
            }
        }.padding(20)
    }

    private var rows: some View {
        LazyVStack(spacing: 0) {
            if queue {
                SavedQueueControls(player: player)
                if player.entries.isEmpty { hint("Queue a song with +. Add it twice to hear it twice.") }
                ForEach(Array(player.entries.enumerated()), id: \.element.id) { index, entry in
                    queueItem(entry, at: index)
                    Divider()
                }
            } else if player.tracks.isEmpty {
                hint("Your music, on this device.\nSave a local PCM WAV copy to listen offline.")
            } else {
                let matches = player.catalog.filter(query)
                if matches.isEmpty { hint("No matches in this library.") }
                ForEach(matches) { track in row(track) }
            }
        }.padding(.horizontal, 20)
    }

    @ViewBuilder private func queueItem(_ entry: Entry, at index: Int) -> some View {
        let selected = player.current == entry
        let name = "queue item \(index + 1) of \(player.entries.count), \(entry.track.title)"
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading))
            : AnyLayout(HStackLayout())
        layout {
            Button { player.select(entry.id) } label: {
                VStack(alignment: .leading) {
                    Text("\(index + 1) · \(entry.track.title)")
                        .lineLimit(dynamicType.isAccessibilitySize ? nil : 2)
                    if selected { Text(player.status).font(.caption) }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(selected ? citrus : paper)
                .accessibilityLabel("Play \(name) from the beginning")
                .accessibilityValue(selected ? player.status : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
            HStack {
                Glyph.up.button("Move up, \(name)") { shift(entry.id, by: -1) }
                    .disabled(index == 0)
                Glyph.down.button("Move down, \(name)") { shift(entry.id, by: 1) }
                    .disabled(index + 1 == player.entries.count)
                Glyph.remove.button("Remove \(name)") { player.remove(entry.id) }.disabled(selected)
            }
        }.padding(.vertical, 7)
    }

    private func shift(_ occurrence: UInt64, by direction: Int) {
        guard let index = player.entries.firstIndex(where: { $0.id == occurrence }) else { return }
        player.move(occurrence, to: index + direction)
    }

    private var brand: some View {
        HStack {
            Glyph.mark.image.foregroundStyle(citrus)
            Text("MPX").font(.title.bold()).tracking(2)
        }
    }

    private var picker: some View {
        Button(player.importing ? "Saving…" : "Save WAV offline") { picking = true }
            .buttonStyle(.plain).font(.headline).multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, dynamicType.isAccessibilitySize ? 10 : 0)
            .frame(minHeight: 46).foregroundStyle(ink)
            .background(citrus, in: RoundedRectangle(cornerRadius: dynamicType.isAccessibilitySize ? 16 : 23))
            .disabled(player.importing)
            .keyboardShortcut("o").help("Save personal copies of selected files. Originals stay unchanged.")
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.title3).foregroundStyle(paper.opacity(0.8)).multilineTextAlignment(.center)
            .padding(.vertical, 40)
    }

    @ViewBuilder private var sections: some View {
        section("Library", false)
        section("Queue · \(player.entries.count)", true)
    }

    @ViewBuilder private var settings: some View {
        if let icons {
            Button { sheet = .settings(icons, icons.used) } label: {
                Text("Settings").frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(citrus)
                .accessibilityHint("Choose the app icon.")
                .accessibilityIdentifier("settings.open")
        }
    }

    private var help: some View {
        Button { sheet = .help } label: {
            Text("Help").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(citrus)
            .keyboardShortcut("/")
            .accessibilityHint("How to save and play WAV files offline.")
            .help("Offline copies and playback (⌘/)")
    }

    private func section(_ title: String, _ showQueue: Bool) -> some View {
        Button(title) { queue = showQueue }.buttonStyle(.plain).font(.headline)
            .frame(minHeight: 44).foregroundStyle(queue == showQueue ? citrus : paper)
            .accessibilityAddTraits(queue == showQueue ? .isSelected : [])
            .overlay(alignment: .bottom) {
                if queue == showQueue { Capsule().fill(citrus).frame(height: 3) }
            }
    }

    @ViewBuilder private func row(_ track: Track) -> some View {
        let name = player.libraryName(track)
        let layout = dynamicType.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                      : AnyLayout(HStackLayout(spacing: 4))
        layout {
            Button { sheet = .recording(track) } label: {
                HStack(spacing: 12) {
                    Cover(track: track, library: player.library).frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.headline).lineLimit(dynamicType.isAccessibilitySize ? nil : 2)
                            .accessibilityLabel(name)
                        Text(track.artist ?? "Artist unavailable").font(.subheadline)
                            .foregroundStyle(paper.opacity(0.8)).lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
                        Text(clock(track.format.seconds)).font(.caption.monospacedDigit()).foregroundStyle(citrus)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show recording, album and artist details")
            HStack(spacing: 4) {
                Glyph.add.button("Queue \(name)") { player.enqueue(track) }
                Glyph.play.button("Play \(name)", primary: true) { player.enqueue(track, play: true) }
            }
        }.padding(.vertical, 12)
        Divider()
    }

    func details(_ track: Track) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button("Done") { sheet = nil }.keyboardShortcut(.cancelAction)
                Cover(track: track, library: player.library).frame(maxWidth: 280)
                Text(track.title).font(.title.bold())
                Button("Rename this copy") { sheet = .rename(track) }
                    .buttonStyle(.bordered).controlSize(.large)
                Text(track.format.summary)
                Text("Saved on this device · \(clock(track.format.seconds))").foregroundStyle(paper.opacity(0.8))
                related("Album", track.album, field: \.album)
                related("Artist", track.artist, field: \.artist)
                Divider()
                Button("Remove this copy…", role: .destructive) { sheet = .removal(track) }
                    .controlSize(.large)
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }.background(ink).foregroundStyle(paper).tint(citrus).preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 550)
        #endif
    }

    @ViewBuilder private func related(_ label: String, _ value: String?, field: KeyPath<Track, String?>) -> some View {
        Text(label).font(.caption.bold()).foregroundStyle(citrus)
        if let value {
            Text(value).font(.headline)
            ForEach(player.tracks.filter { $0[keyPath: field] == value }) { item in
                Button(item.title) { sheet = .recording(item) }.buttonStyle(.plain)
                    .accessibilityLabel(player.libraryName(item))
            }
        } else { Text("Unavailable in this copy") }
    }
}

// The command-line SDK can provide the State wrapper without the State macro.
typealias ViewState<Value> = SwiftUI.State<Value>
