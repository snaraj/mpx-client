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
            Text("Keep playback events in memory for up to 5 minutes. Recording stops after 15 minutes. Turning this off clears events. Nothing is sent.")
                .font(.callout).foregroundStyle(paper.opacity(0.8)).fixedSize(horizontal: false, vertical: true)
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
    private let journal = PlaybackJournal.shared
    @Environment(\.dismiss) private var dismiss
    @ViewState private var report = PlaybackJournal.shared.snapshot()
    @ViewState private var query = ""
    @ViewState private var selected = -1
    @ViewState private var failures = false
    @ViewState private var preview: PlaybackReport?
    @ViewState private var contents = ""
    @ViewState private var message = ""
    @ViewState private var exporting = false
    @ViewState private var remaining = 0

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
