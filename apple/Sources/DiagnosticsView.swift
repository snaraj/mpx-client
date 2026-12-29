import SwiftUI
import UniformTypeIdentifiers

private struct IncidentDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let content: Data
    init(_ text: String) { content = Data(text.utf8) }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: content)
    }
}

struct DiagnosticsSettings: View {
    let playing: Bool
    private let journal = PlaybackJournal.shared
    @ViewState private var show = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Developer mode", isOn: Binding(get: { journal.mode != .off }, set: {
                if $0 { journal.start(inProgress: playing); show = true }
                else { journal.disable() }
            })).font(.headline).tint(citrus).accessibilityIdentifier("diagnostics.toggle")
            Text("Keep playback events in memory for up to 5 minutes. Recording stops after 15 minutes. Turning this off clears events. Sharing and server timing require separate permission.")
                .font(.callout).foregroundStyle(paper.opacity(0.8)).fixedSize(horizontal: false, vertical: true)
            #if os(macOS)
            if journal.live.state == .sharing {
                Button("Stop sharing") { journal.revokeLive() }.buttonStyle(.bordered)
            }
            #endif
            if journal.mode != .off {
                Button { show = true } label: {
                    Label(journal.mode == .recording ? "Diagnostics · Recording" : "Diagnostics · Stopped",
                          systemImage: "list.bullet.rectangle").frame(minHeight: 44)
                }.foregroundStyle(citrus).buttonStyle(.plain)
            }
        }.sheet(isPresented: $show) { DiagnosticsView() }
    }
}

struct DiagnosticsView: View {
    private let journal: PlaybackJournal
    @Environment(\.dismiss) private var dismiss
    @ViewState private var report: PlaybackReport?
    @ViewState private var query = ""
    @ViewState private var selected = -1
    @ViewState private var failures = false
    @ViewState private var preview: PlaybackReport?
    @ViewState private var contents = ""
    @ViewState private var message = ""
    @ViewState private var exporting = false
    @ViewState private var remaining = 0
    @ViewState private var confirmTiming = false
    @ViewState private var pendingSource: UUID?
    @ViewState private var approvalEpoch: UInt64?
    #if os(macOS)
    @ViewState private var confirmSharing = false
    #endif

    init(journal: PlaybackJournal = .shared) {
        self.journal = journal
        _report = ViewState(initialValue: journal.snapshot())
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Diagnostics") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let preview {
                        previewView(preview)
                    } else if let report {
                        liveView(report)
                    } else { Text("Recording off. Events cleared.") }
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.foregroundStyle(paper).background(ink).preferredColorScheme(.dark)
            .accessibilityAction(.escape) { dismiss() }
            .task {
                while !Task.isCancelled {
                    refresh()
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                }
            }
            .onChange(of: journal.epoch) { refresh() }
            .fileExporter(isPresented: $exporting, document: IncidentDocument(contents),
                          contentType: .plainText, defaultFilename: "MPX-Diagnostics.jsonl") { result in
                if case .failure = result { message = "Could not save. Try another location." }
                else { message = "Saved." }
            }
        #if os(macOS)
            .frame(minWidth: 350, idealWidth: 480, minHeight: 450, idealHeight: 600)
        #endif
    }

    private func refresh() {
        let current = journal.snapshot()
        if report?.epoch != current?.epoch { selected = -1 }
        report = current
        if let preview, !journal.current(preview) { closePreview() }
        if let deadline = journal.deadline {
            remaining = max(0, Int(ContinuousClock.now.duration(to: deadline).components.seconds))
        }
    }

    private func closePreview() {
        exporting = false
        contents = ""
        preview = nil
        message = ""
    }

    @ViewBuilder private var permissions: some View {
        #if os(macOS)
        switch journal.live.state {
        case .ready:
            Button("Share live events…") { approvalEpoch = journal.epoch; confirmSharing = true }
                .alert("Trust the local reader?", isPresented: $confirmSharing) {
                    Button("Share for 2 minutes") { if approvalEpoch == journal.epoch { journal.grantLive() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The program attached at launch can keep or forward new events for all attempts, including relative times. Only allow a reader you opened and trust. Stop sharing at any time here.")
                }
        case .sharing:
            Text("Sharing new events · \(journal.live.dropped) skipped")
                .font(.headline).foregroundStyle(citrus)
            Button("Stop sharing") { journal.revokeLive() }
        case .ended:
            Text("Live sharing ended · \(journal.live.dropped) skipped. Start a new reader to share again.")
        case .unavailable: EmptyView()
        }
        #endif
        if journal.permission != nil {
            Button("Cancel server timing") { journal.cancelTiming() }
        } else if let source = journal.timingSource {
            Button("Time next server read…") {
                approvalEpoch = journal.epoch
                pendingSource = source
                confirmTiming = true
            }
                .alert("Does this server support timing?", isPresented: $confirmTiming) {
                    Button("Confirm support and request once") {
                        if let pendingSource, approvalEpoch == journal.epoch {
                            journal.allowTiming(for: pendingSource)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("For 2 minutes, the next Play on this connection can ask for server time on its first range. Older servers may end playback. The remaining wait includes transit and scheduling.")
                }
        }
    }

    @ViewBuilder private func liveView(_ report: PlaybackReport) -> some View {
        let latest = report.records.last?.op ?? 0
        let op = selected == -1 ? latest : selected
        let rows = report.records.filter { op == 0 || $0.op == op }
        let options = Set(report.records.map(\.op)).sorted(by: >)
        let active = journal.mode == .recording
        Text((active ? "Recording · " : "Stopped · clearing in ") + clock(Double(remaining)))
            .foregroundStyle(citrus).font(.headline.monospacedDigit())
        HStack {
            if active { Button("Stop") { journal.stop(); refresh() } }
            Button("Clear") { journal.clear(); refresh() }
        }.buttonStyle(.bordered)
        if active { permissions.buttonStyle(.bordered) }
        if options.isEmpty {
            Text(active ? "Press Play, then return here to inspect the attempt." : "No events left.")
        } else {
            Picker("Attempt", selection: $selected) {
                Text("Latest").tag(-1)
                Text("All").tag(0)
                ForEach(options, id: \.self) { Text("Attempt \($0)").tag($0) }
            }.pickerStyle(.menu)
            if let last = rows.last {
                let fault = rows.first { $0.op == last.op && $0.result.failed }
                Text((fault ?? last).explanation).font(.headline).accessibilityAddTraits(.isHeader)
                Text("Preview includes all events for the selected attempt or window. Filters only change the list.")
                    .font(.callout)
                Button("Preview report") {
                    var chosen = report
                    chosen.records = rows
                    guard journal.current(chosen) else { refresh(); return }
                    contents = chosen.jsonLines()
                    preview = chosen
                }.buttonStyle(.bordered)
            } else { Text("This attempt expired. Choose Latest.") }
            Text("Lost \(report.lost) · Expired \(report.expired) · Repeats \(report.suppressed)")
                .font(.caption).foregroundStyle(paper.opacity(0.8))
            TextField("Search by stage or result", text: $query).textFieldStyle(.roundedBorder)
            Toggle("Failures only", isOn: $failures).tint(citrus)
            let matches = rows.filter {
                (!failures || $0.result.failed) && (query.isEmpty || $0.label.localizedCaseInsensitiveContains(query))
            }
            if matches.isEmpty { Text("No matching events.") }
            else if let first = rows.first {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(matches.reversed()) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.label).font(.body.monospaced()).foregroundStyle(row.result.failed ? citrus : paper)
                            Text("Attempt \(row.op) · +\(row.elapsed(from: first.time)) ms").font(.caption)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    @ViewBuilder private func previewView(_ selection: PlaybackReport) -> some View {
        #if os(macOS)
        if journal.live.state == .sharing {
            Button("Stop sharing") { journal.revokeLive() }.buttonStyle(.bordered)
        }
        #endif
        Text("Report preview").font(.headline).foregroundStyle(citrus)
        Text("Relative times can reveal activity. Your clipboard may sync. Anyone with the report can keep a copy.")
        Button("Copy events") {
            guard journal.current(selection) else { closePreview(); return }
            #if os(iOS)
            UIPasteboard.general.string = contents
            message = "Copied."
            #else
            NSPasteboard.general.clearContents()
            message = NSPasteboard.general.setString(contents, forType: .string) ? "Copied." : "Could not copy."
            #endif
        }.buttonStyle(.bordered)
        Button("Export JSON Lines") {
            if journal.current(selection) { exporting = true } else { closePreview() }
        }.buttonStyle(.bordered)
        Button("Back to events") { closePreview() }.buttonStyle(.bordered)
        if !message.isEmpty { Text(message) }
        LazyVStack(alignment: .leading, spacing: 10) {
            let lines = contents.split(separator: "\n")
            ForEach(lines.indices, id: \.self) { line in
                Text(verbatim: String(lines[line])).font(.caption.monospaced())
            }
        }
    }
}
