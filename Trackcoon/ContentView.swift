import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TrackcoonCore

private func clock(_ seconds: Double) -> String {
    let t = Int(exactly: seconds.rounded()) ?? 0
    return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
}

// MARK: - MIDI setlist rows

private struct Entry: Identifiable {
    var id = UUID()
    let file: MIDIFile
    let filename: String
    var song: TimelineEngine.Song
    var customGap: UInt64?
    var ending = "Automatic"
    var start: UInt64 = 1
    var end: UInt64 = 1
    var warnings: [MIDIDiagnostic] { song.diagnostics.filter { $0.severity == .warning } }
    var range: String {
        let a = Int(song.analysis.minimumBPM.rounded())
        let b = Int(song.analysis.maximumBPM.rounded())
        return a == b ? "\(a)" : "\(a)–\(b)"
    }
}

private struct EditCell: View {
    let value: String
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var editing: Bool
    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .focused($editing)
            .onAppear { draft = value }
            .onChange(of: value) { _, v in draft = v }
            .onSubmit { editing = false }
            .onExitCommand {
                draft = value
                editing = false
            }
            .onChange(of: editing) { _, active in
                if !active && draft != value {
                    let input = draft
                    draft = value
                    commit(input)
                }
            }
    }
}

// MARK: - Table drag and drop

// Each drag gets a fresh overlay above the table’s scrolling content.
private final class ReorderGuide: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    var originRow = NSRect.zero
    var insertion: CGFloat = 0
    var name = ""
    var positions = ""
    var moving = false

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(rect: bounds).addClip()
        let accent = NSColor.controlAccentColor
        accent.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: originRow.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
        let y = min(bounds.maxY - 4, max(4, insertion))
        if moving {
            accent.setFill()
            NSBezierPath(rect: NSRect(x: 8, y: y - 1.5, width: max(0, bounds.width - 16), height: 3)).fill()
            NSBezierPath(ovalIn: NSRect(x: 4, y: y - 4, width: 8, height: 8)).fill()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]
        let text = (positions + "     " + name) as NSString
        let width = min(max(0, bounds.width - 24), 390, ceil(text.size(withAttributes: attrs).width) + 24)
        let box = NSRect(x: bounds.maxX - width - 12, y: y > 38 ? y - 33 : y + 6, width: width, height: 27)
        let path = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        (moving ? accent : NSColor.separatorColor).setStroke()
        path.lineWidth = 1.5
        path.stroke()
        text.draw(in: box.insetBy(dx: 12, dy: 6), withAttributes: attrs)
    }
}

private struct ReorderGrip: NSViewRepresentable {
    let name: String
    let moveTo: (Int) -> Void
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.name = name
        view.moveTo = moveTo
    }

    final class Handle: NSView {
        var name = ""
        var moveTo: ((Int) -> Void)?
        private weak var table: NSTableView?
        private var source = -1
        private var commit: ((Int) -> Void)?
        private var activeGuide: ReorderGuide?
        override var acceptsFirstResponder: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {
            activeGuide?.removeFromSuperview()
            activeGuide = nil
            var parent = superview
            while let view = parent, !(view is NSTableView) { parent = view.superview }
            guard let list = parent as? NSTableView else { return }
            table = list
            source = list.row(at: list.convert(event.locationInWindow, from: nil))
            commit = moveTo
            let guide = ReorderGuide()
            guide.name = name
            guide.wantsLayer = true
            guide.layer?.zPosition = 1
            activeGuide = guide
        }

        private func target(_ list: NSTableView, _ event: NSEvent) -> (slot: Int, position: Int)? {
            let p = list.convert(event.locationInWindow, from: nil)
            guard list.visibleRect.contains(p), (0..<list.numberOfRows).contains(source) else { return nil }
            let row = list.row(at: p)
            let slot = row < 0 ? (p.y < 0 ? 0 : list.numberOfRows) : row + (p.y >= list.rect(ofRow: row).midY ? 1 : 0)
            return (slot, slot > source ? slot - 1 : slot)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let list = table, let guide = activeGuide,
                let host = list.enclosingScrollView, list.numberOfColumns > 0
            else { return }
            _ = list.autoscroll(with: event)
            guard let drop = target(list, event) else {
                guide.removeFromSuperview()
                NSCursor.operationNotAllowed.set()
                return
            }
            NSCursor.closedHand.set()
            // The scroll view can extend under translucent sidebars. Use the actual cells.
            let first = list.frameOfCell(atColumn: 0, row: source)
            let lastCell = list.frameOfCell(atColumn: list.numberOfColumns - 1, row: source)
            let cells = first.union(lastCell)
            var area = list.visibleRect
            area.origin.x = cells.minX
            area.size.width = cells.width
            guide.frame = host.convert(area.intersection(list.visibleRect), from: list)
            if guide.superview !== host || host.subviews.last !== guide {
                host.addSubview(guide, positioned: .above, relativeTo: nil)
            }
            guide.originRow = guide.convert(list.rect(ofRow: source), from: list)
            let last = drop.slot == list.numberOfRows
            let edge = guide.convert(list.rect(ofRow: last ? drop.slot - 1 : drop.slot), from: list)
            guide.insertion = last ? edge.maxY : edge.minY
            guide.moving = drop.position != source
            guide.positions = guide.moving ? "#\(source + 1)  →  #\(drop.position + 1)" : "#\(source + 1)"
            guide.needsDisplay = true
            guide.displayIfNeeded()
        }
        override func mouseUp(with event: NSEvent) {
            NSCursor.arrow.set()
            activeGuide?.removeFromSuperview()
            activeGuide = nil
            defer {
                table = nil
                commit = nil
                source = -1
            }
            guard let list = table, let drop = target(list, event) else { return }
            if drop.position != source {
                commit?(drop.position)
            } else {
                list.selectRowIndexes(IndexSet(integer: source), byExtendingSelection: false)
            }
        }
    }
}

// MARK: - Shared file and inspector controls

extension View {
    func confirmClearList(_ presented: Binding<Bool>, message: String, action: @escaping () -> Void) -> some View {
        alert("Clear entire list?", isPresented: presented) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive, action: action)
        } message: {
            Text("\(message) Source files stay on disk.")
        }
    }
}

struct FileTools: CustomizableToolbarContent {
    var midi = false
    var busy = false
    let hasSelection: Bool
    let hasFiles: Bool
    let add: () -> Void
    let remove: () -> Void
    let clear: () -> Void

    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "add", placement: .principal) {
            Button(midi ? "Add MIDI…" : "Add Audio…", systemImage: "plus", action: add)
                .help(midi ? "Add MIDI files" : "Add audio files or folders")
                .keyboardShortcut("o").disabled(busy)
        }
        ToolbarItem(id: "remove", placement: .principal) {
            Button("Remove", systemImage: "minus", action: remove)
                .help("Remove selection from list").disabled(busy || !hasSelection)
        }
        ToolbarItem(id: "clear", placement: .principal) {
            Button("Clear All", systemImage: "trash", action: clear)
                .help("Clear list").disabled(busy || !hasFiles)
        }
    }
}

struct InspectorButton: CustomizableToolbarContent {
    @Binding var presented: Bool
    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "inspector", placement: .primaryAction) {
            Button("Toggle Inspector", systemImage: "sidebar.right") { presented.toggle() }
                .help("Toggle inspector").keyboardShortcut("i", modifiers: [.command, .option])
        }
    }
}

struct AudioPlaceholder: View {
    let detail: String
    let choose: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label("Drop audio files here", systemImage: "waveform")
        } description: {
            Text(detail)
        } actions: {
            Button("Choose Audio Files…", action: choose).controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Workspace navigation and MIDI Merge

struct ContentView: View {
    @State private var page = 0
    @State private var rows: [Entry] = []
    @State private var selection: UUID?
    @AppStorage("midi.inspector") private var inspector = true
    @State private var tab = 0
    @State private var offset: UInt64 = 0
    @State private var session: TimelineEngine.Session?
    @State private var message = ""
    @State private var saved = ""
    @State private var markerSettings = MarkerEngine.Settings()
    @State private var showingSettings = false
    @State private var clearing = false
    @State private var resetIndividualGaps = false
    @State private var gapDraft = 0
    @AppStorage("midi.defaultGapBars") private var storedGap = 0
    private var defaultGap: Int { min(99999, max(0, storedGap)) }
    private var selected: Entry? { rows.first { $0.id == selection } }
    private var warningCount: Int { rows.reduce(0) { $0 + $1.warnings.count } }
    private var midiType: UTType { UTType(filenameExtension: "mid") ?? .data }

    var body: some View {
        Group {
            if #available(macOS 15, *) {
                tools.tabViewStyle(.sidebarAdaptable)
                    .toolbar(removing: .sidebarToggle)
            } else {
                tools
            }
        }
        .frame(minWidth: 1000, idealWidth: 1220, minHeight: 500, idealHeight: 650)
    }

    // Keep the setlist here so Audio Merge can link clips by stable row ID after a reorder.
    private var tools: some View {
        TabView(selection: $page) {
            midiPage.tabItem { Label("MIDI Merge", systemImage: "music.note.list") }.tag(0)
            AudioWorkspace(
                openMIDI: { page = 0 },
                midiTargets: rows.map { AudioMap.Target(id: $0.id, filename: $0.song.filename, name: $0.song.name) },
                songs: rows.map(\.song), offset: offset
            ) { clips in
                var updated = rows
                for i in rows.indices {
                    updated[i].song.audio = clips.filter { $0.target == rows[i].id }
                }
                return rebuild(updated)
            }
            .tabItem { Label("Audio Merge", systemImage: "waveform.path") }.tag(1)
            StereoAnalyzerView().tabItem { Label("Stereo Analyzer", systemImage: "waveform") }.tag(2)
            AudioConverterView().tabItem { Label("Audio Converter", systemImage: "arrow.triangle.2.circlepath") }.tag(3)
        }
    }

    private var midiPage: some View {
        VStack(spacing: 0) {
            table
            Divider()
            statusBar
        }
        .inspector(isPresented: $inspector) {
            VStack(spacing: 0) {
                if !showingSettings {
                    Picker("Inspector", selection: $tab) {
                        Text("Track").tag(0)
                        Text("Markers").tag(1)
                        Text("Diagnostics").tag(2)
                    }.labelsHidden().pickerStyle(.segmented).padding(12)
                    Divider()
                }
                if showingSettings {
                    settingsView
                } else if let row = selected {
                    if tab == 0 {
                        trackInfo(row).id(row.id)
                    } else if tab == 1 {
                        markerList(row).id(row.id)
                    } else {
                        diagnostics(row)
                    }
                } else {
                    ContentUnavailableView(
                        "No Selection",
                        systemImage: "sidebar.right",
                        description: Text("Select a track to inspect it.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.inspectorColumnWidth(min: 285, ideal: 310, max: 430)
        }
        .navigationTitle("MIDI Merge")
        .toolbar(removing: .sidebarToggle)
        .toolbar { controls }
        .confirmClearList($clearing, message: "This removes the setlist and its edits.") {
            selection = nil
            rebuild([])
        }
        .alert("Trackcoon", isPresented: Binding(get: { !message.isEmpty }, set: { if !$0 { message = "" } })) {
            Button("OK") { message = "" }
        } message: {
            Text(message)
        }
    }

    @ToolbarContentBuilder private var controls: some CustomizableToolbarContent {
        FileTools(
            midi: true, hasSelection: selected != nil, hasFiles: !rows.isEmpty,
            add: chooseFiles, remove: { remove(selection) }, clear: { clearing = true })
        ToolbarItem(id: "actions", placement: .principal) {
            Menu("Track Actions", systemImage: "ellipsis.circle") {
                if let row = selected { actions(row) }
                Divider()
                Button("Sort by Filename") {
                    rebuild(rows.sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending })
                }
            }.disabled(rows.isEmpty)
        }
        ToolbarItem(id: "session", placement: .primaryAction) {
            Button("Session Settings", systemImage: "slider.horizontal.3") {
                inspector = true
                showingSettings = true
            }.help("Initial offset, gap and marker settings")
        }
        InspectorButton(presented: $inspector)
    }

    private var table: some View {
        Table(of: Entry.self, selection: $selection) {
            TableColumn("#") { row in
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                    Text(String((rows.firstIndex { $0.id == row.id } ?? 0) + 1))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        ReorderGrip(name: row.song.name) { destination in
                            if let i = rows.firstIndex(where: { $0.id == row.id }) { move(row.id, destination - i) }
                        }
                    }.help("Drag to reorder")
            }.width(48)
            TableColumn("Track Name") { row in
                HStack {
                    EditCell(value: row.song.name) { edit(row.id, .name($0)) }
                    if !row.warnings.isEmpty {
                        Button {
                            selection = row.id
                            inspector = true
                            tab = 2
                        } label: {
                            Image(systemName: "exclamationmark.triangle")
                        }.buttonStyle(.plain).help(row.warnings.map { $0.message }.joined(separator: "\n"))
                    }
                }
            }.width(min: 145, ideal: 230)
            TableColumn("Start Bar") { Text(String($0.start)) }.width(78)
            TableColumn("Bars") { row in EditCell(value: String(row.end - row.start)) { edit(row.id, .bars($0)) } }
                .width(60)
            TableColumn("Gap") { row in EditCell(value: String(row.song.gap.bars)) { edit(row.id, .gap($0)) } }.width(
                54)
            TableColumn("Duration") { Text(clock(max($0.song.analysis.seconds, $0.song.audioDuration))) }.width(88)
            TableColumn("BPM") { Text($0.range) }.width(86)
        } rows: {
            ForEach(rows) { row in
                TableRow(row).draggable(row.id.uuidString)
            }.dropDestination(for: String.self) { destination, tokens in
                guard let token = tokens.first, let i = rows.firstIndex(where: { $0.id.uuidString == token }) else {
                    return
                }
                let j = destination > i ? destination - 1 : destination
                if i != j { move(rows[i].id, j - i) }
            }
        }
        .monospacedDigit()
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let row = rows.first(where: { ids.contains($0.id) }) { actions(row) }
        }
        .onDeleteCommand { remove(selection) }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView {
                    Label("Drop MIDI files here", systemImage: "music.note.list")
                } description: {
                    Text("MIDI Type 0 and Type 1 files")
                } actions: {
                    Button("Choose MIDI Files…", action: chooseFiles).controlSize(.large)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            add(urls)
            return true
        }
    }

    @ViewBuilder private func actions(_ row: Entry) -> some View {
        Button("Move Up", systemImage: "arrow.up") { move(row.id, -1) }.disabled(rows.first?.id == row.id)
        Button("Move Down", systemImage: "arrow.down") { move(row.id, 1) }.disabled(rows.last?.id == row.id)
        Button("Duplicate", systemImage: "plus.square.on.square") {
            guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
            var copy = row
            copy.id = UUID()
            var items = rows
            items.insert(copy, at: index + 1)
            if rebuild(items) { selection = copy.id }
        }
        Button("Remove", systemImage: "minus.circle") { remove(row.id) }
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            if rows.contains(where: { !$0.song.audio.isEmpty }) {
                Text("\(rows.reduce(0) { $0 + $1.song.audio.count }) audio files")
            }
            Text("\(rows.count) tracks")
            Text("\(session?.totalBars ?? 0) bars")
            Label(clock(session?.totalSeconds ?? 0), systemImage: "clock")
            if warningCount > 0 {
                Button {
                    selection = rows.first { !$0.warnings.isEmpty }?.id
                    tab = 2
                    showingSettings = false
                    inspector = true
                } label: {
                    Label("\(warningCount) warnings", systemImage: "exclamationmark.triangle")
                }.buttonStyle(.plain)
            }
            Spacer()
            if !saved.isEmpty { Text(saved).lineLimit(1) }
            if let session, !rows.isEmpty { Text("\(session.ppq) PPQ") }
            Button("Export MIDI…", systemImage: "square.and.arrow.up", action: exportMIDI)
                .buttonStyle(.borderedProminent).fixedSize()
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(rows.isEmpty)
        }.font(.callout).monospacedDigit().lineLimit(1).padding(10)
    }

    // MARK: - MIDI inspector

    private func trackInfo(_ row: Entry) -> some View {
        let a = row.song.analysis
        return Form {
            Section("Source") {
                LabeledContent("File", value: row.filename)
                LabeledContent("Resolution", value: "\(row.song.ppq) PPQ")
                if a.names.count > 1 {
                    Menu("Use Track Name") {
                        ForEach(a.names, id: \.self) { name in Button(name) { edit(row.id, .name(name)) } }
                    }
                }
            }
            Section("Timing") {
                LabeledContent("Start Bar", value: String(row.start))
                if !row.song.audio.isEmpty {
                    LabeledContent("Linked audio files", value: String(row.song.audio.count))
                    LabeledContent("Longest audio file", value: String(format: "%.3f s", row.song.audioDuration))
                    if row.end - row.start > a.bars { Text("Extended to fit audio").foregroundStyle(Color.accentColor) }
                }
                LabeledContent("End Bar", value: String(row.end))
                LabeledContent("Tempo", value: row.range + " BPM")
                if let m = a.meters.first?.meter, let last = a.meters.last?.meter {
                    LabeledContent(
                        "Meter", value: "\(m.numerator)/\(m.denominator) → \(last.numerator)/\(last.denominator)")
                }
                Picker("Ending", selection: Binding(get: { row.ending }, set: { edit(row.id, .ending($0)) })) {
                    ForEach(["Automatic", "End Marker", "End of Track", "Manual"], id: \.self) { Text($0) }
                }
                Text("Automatic keeps the entire track, including trailing silence. Editing Bars sets Manual.").font(
                    .caption
                ).foregroundStyle(.secondary)
            }
            Section("Gap After Track") {
                Stepper(
                    "\(row.song.gap.bars) bars",
                    value: Binding(get: { Int(row.song.gap.bars) }, set: { edit(row.id, .gap(String($0))) }),
                    in: 0...99999)
                Picker("Tempo", selection: Binding(get: { tempoChoice(row) }, set: { edit(row.id, .tempo($0)) })) {
                    ForEach(["Previous", "Next", "Custom"], id: \.self) { Text($0) }
                }
                if case .custom(let bpm) = row.song.gap.tempo {
                    LabeledContent("BPM") { EditCell(value: String(bpm)) { edit(row.id, .bpm($0)) }.frame(width: 75) }
                }
                Picker("Meter", selection: Binding(get: { meterChoice(row) }, set: { edit(row.id, .meter($0)) })) {
                    ForEach(["Previous", "Next", "Custom"], id: \.self) { Text($0) }
                }
                if case .custom(let n, let d) = row.song.gap.signature {
                    LabeledContent("Signature") {
                        EditCell(value: "\(n)/\(d)") { edit(row.id, .signature($0)) }.frame(width: 75)
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private func tempoChoice(_ row: Entry) -> String {
        switch row.song.gap.tempo {
        case .previous: return "Previous"
        case .next: return "Next"
        case .custom: return "Custom"
        }
    }

    private func meterChoice(_ row: Entry) -> String {
        switch row.song.gap.signature {
        case .previous: return "Previous"
        case .next: return "Next"
        case .custom: return "Custom"
        }
    }

    @ViewBuilder private func markerList(_ row: Entry) -> some View {
        if let session, let index = rows.firstIndex(where: { $0.id == row.id }),
            let all = try? MarkerEngine().build(session, settings: markerSettings)
        {
            let cues = all.filter { $0.songIndex == index + 1 }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(row.song.name).font(.headline)
                    Text("Export markers · session ticks").font(.caption).foregroundStyle(.secondary)
                    if cues.isEmpty { Text("No markers").foregroundStyle(.secondary) }
                    ForEach(cues, id: \.id) { cue in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                EditCell(value: cue.text) { input in
                                    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !name.isEmpty { updateCue(row.id, cue.id, .rename(name)) }
                                }.accessibilityLabel("Marker name")
                                Text(String(cue.tick)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Button {
                                updateCue(row.id, cue.id, .remove)
                            } label: {
                                Image(systemName: "minus.circle")
                            }.buttonStyle(.borderless).help("Remove from export")
                        }
                    }
                    if !row.song.markerEdits.isEmpty {
                        Button("Reset Marker Edits") { updateCue(row.id, nil, nil) }
                    }
                    Divider()
                    DisclosureGroup("Source only · local ticks") {
                        let original = row.song.analysis.markers
                        ForEach(original.indices, id: \.self) { i in
                            LabeledContent(original[i].text, value: String(original[i].tick)).font(.caption)
                        }
                    }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func updateCue(_ id: UUID, _ key: MarkerEngine.ID?, _ change: MarkerEngine.Edit?) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        var next = rows
        if let key { next[i].song.markerEdits[key] = change } else { next[i].song.markerEdits.removeAll() }
        rebuild(next)
    }

    @ViewBuilder private func diagnostics(_ row: Entry) -> some View {
        let items = row.song.diagnostics
        if items.isEmpty {
            ContentUnavailableView("No Issues", systemImage: "checkmark.circle")
        } else {
            List(items.indices, id: \.self) { i in
                let item = items[i]
                VStack(alignment: .leading, spacing: 5) {
                    Label(
                        item.severity.rawValue.capitalized,
                        systemImage: item.severity == .info ? "info.circle" : "exclamationmark.triangle"
                    ).font(.headline)
                    Text(item.message).fixedSize(horizontal: false, vertical: true)
                    if let byte = item.byteOffset { Text("Byte \(byte)").foregroundStyle(.secondary) }
                    if let tick = item.tick { Text("Tick \(tick)").foregroundStyle(.secondary) }
                }.padding(.vertical, 6)
            }
        }
    }

    @State private var draftSettings = MarkerEngine.Settings()
    @State private var draftOffset = 0
    @State private var settingsError = ""
    private var settingsView: some View {
        VStack(alignment: .leading) {
            Text("Session Settings").font(.title2.bold()).padding(.horizontal)
            Form {
                Stepper(
                    "Initial Offset: \(draftOffset) \(draftOffset == 1 ? "bar" : "bars")", value: $draftOffset,
                    in: 0...99999)
                Stepper(
                    "Gap Between Tracks: \(gapDraft) \(gapDraft == 1 ? "bar" : "bars")", value: $gapDraft, in: 0...99999
                )
                .help("Saved for future sessions. No default gap after the last track.")
                if rows.contains(where: { $0.customGap != nil }) {
                    Toggle("Replace individual gaps with the default", isOn: $resetIndividualGaps)
                }
                Section("Markers") {
                    Toggle("Add Start Marker", isOn: $draftSettings.addStartMarker)
                    TextField("Start Pattern", text: $draftSettings.startPattern).disabled(
                        !draftSettings.addStartMarker)
                    Toggle("Add End Marker", isOn: $draftSettings.addEndMarker)
                    TextField("End Pattern", text: $draftSettings.endPattern).disabled(!draftSettings.addEndMarker)
                    Text("{name}   {filename}   {index}   {index:02}").font(.caption.monospaced()).foregroundStyle(
                        .secondary)
                    Toggle("Preserve Original Markers", isOn: $draftSettings.preserveOriginalMarkers)
                    Toggle("Remove Original Boundary Markers", isOn: $draftSettings.removeOriginalBoundaryMarkers)
                        .disabled(!draftSettings.preserveOriginalMarkers)
                }
            }.formStyle(.grouped)
            HStack {
                Text(settingsError).font(.caption)
                Spacer()
                Button("Cancel") { showingSettings = false }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    var next = rows
                    if resetIndividualGaps {
                        for i in next.indices { next[i].customGap = nil }
                    }
                    if rebuild(next, applyingSettings: true) { showingSettings = false }
                }.keyboardShortcut(.defaultAction)
            }.padding(.horizontal)
        }.padding(.vertical)
            .onAppear {
                draftSettings = markerSettings
                draftOffset = Int(offset)
                gapDraft = defaultGap
                resetIndividualGaps = false
                settingsError = ""
            }
    }

    private enum Edit {
        case name(String), bars(String), gap(String), ending(String), tempo(String), meter(String), bpm(String),
            signature(String)
    }

    private func edit(_ id: UUID, _ action: Edit) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        var items = rows
        var row = items[i]
        var mode: MIDIAnalyzer.Mode?
        switch action {
        case .name(let input):
            let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                message = "Enter a track name."
                return
            }
            row.song.name = name
        case .bars(let input):
            guard let count = UInt64(input), (1...9999999).contains(count) else {
                message = "Enter a positive number of bars up to 9999999."
                return
            }
            mode = .manual(bars: count)
            row.ending = "Manual"
        case .ending(let value):
            row.ending = value
            switch value {
            case "End Marker": mode = .endMarker
            case "End of Track": mode = .endOfTrack
            case "Manual": mode = .manual(bars: row.song.analysis.bars)
            default: mode = .automatic
            }
        case .gap(let input):
            guard let gap = UInt64(input), gap <= 99999 else {
                message = "Enter a gap from 0 to 99999 bars."
                return
            }
            row.customGap = gap
        case .tempo(let value):
            row.song.gap.tempo = value == "Next" ? .next : value == "Previous" ? .previous : .custom(bpm: 120)
        case .meter(let value):
            row.song.gap.signature =
                value == "Next" ? .next : value == "Previous" ? .previous : .custom(numerator: 4, denominator: 4)
        case .bpm(let input):
            guard let bpm = Double(input.replacingOccurrences(of: ",", with: ".")), (4...60000000).contains(bpm) else {
                message = "Enter a valid MIDI tempo."
                return
            }
            row.song.gap.tempo = .custom(bpm: bpm)
        case .signature(let input):
            let parts = input.components(separatedBy: "/")
            guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]), (1...255).contains(n),
                (1...32768).contains(d), d.nonzeroBitCount == 1
            else {
                message = "Enter a meter such as 7/8."
                return
            }
            row.song.gap.signature = .custom(numerator: n, denominator: d)
        }
        if let mode {
            do {
                let audio = row.song.audio
                let edits = row.song.markerEdits
                let name = row.song.name
                row.song = try TimelineEngine.Song(row.file, filename: row.filename, mode: mode, gap: row.song.gap)
                row.song.name = name
                row.song.markerEdits = edits
                row.song.audio = audio
            } catch {
                message = "This ending is unavailable. Try Automatic or enter Bars manually."
                return
            }
        }
        items[i] = row
        if rebuild(items) { selection = id }
    }

    /// Validate the timeline and marker templates before committing any edits to the visible setlist.
    @discardableResult private func rebuild(_ input: [Entry], applyingSettings: Bool = false) -> Bool {
        do {
            var entries = input
            let gap = UInt64(applyingSettings ? gapDraft : defaultGap)
            let newOffset = applyingSettings ? UInt64(draftOffset) : offset
            let settings = applyingSettings ? draftSettings : markerSettings
            for i in entries.indices {
                entries[i].song.gap.bars = entries[i].customGap ?? (i == entries.count - 1 ? 0 : gap)
            }
            let timeline = try TimelineEngine().build(entries.map { $0.song }, initialOffset: newOffset)
            _ = try MarkerEngine().build(timeline, settings: settings)
            var next = entries
            for i in next.indices {
                next[i].start = timeline.positions[i].startBar
                next[i].end = timeline.positions[i].endBar
            }
            if applyingSettings {
                offset = newOffset
                markerSettings = settings
                storedGap = gapDraft
            }
            rows = next
            session = timeline
            saved = ""
            return true
        } catch {
            if applyingSettings {
                settingsError = "Check your patterns, offset and gap."
                return false
            }
            message = "Unable to build the session. Check PPQ, lengths and marker patterns.\n\(error)"
            return false
        }
    }

    private func move(_ id: UUID, _ delta: Int) {
        guard let i = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(i + delta) else { return }
        var next = rows
        next.insert(next.remove(at: i), at: i + delta)
        if rebuild(next) { selection = id }
    }

    private func remove(_ id: UUID?) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        var next = rows
        next.remove(at: i)
        if rebuild(next) { selection = next.isEmpty ? nil : next[min(i, next.count - 1)].id }
    }

    // MARK: - MIDI import and export

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [midiType]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { add(panel.urls) }
    }

    private func add(_ urls: [URL]) {
        var added: [Entry] = []
        var errors: [String] = []
        for url in urls.sorted(by: {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            do {
                guard url.isFileURL, ["mid", "midi"].contains(url.pathExtension.lowercased()) else {
                    errors.append(name + " — Choose a MIDI file.")
                    continue
                }
                let file = try MIDIParser().parse(Data(contentsOf: url))
                let song = try TimelineEngine.Song(file, filename: name)
                added.append(Entry(file: file, filename: name, song: song))
            } catch TimelineEngine.Failure.invalidSource(let issues) {
                errors.append(name + " — " + issues.map { $0.message }.joined(separator: " "))
            } catch { errors.append(name + " — \(error)") }
        }
        if !added.isEmpty, rebuild(rows + added) { selection = added.first?.id }
        if !errors.isEmpty { message = errors.joined(separator: "\n") }
    }

    private func exportMIDI() {
        guard let session, !rows.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [midiType]
        panel.nameFieldStringValue = "Trackcoon.mid"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try MIDIMergeEngine().merge(session, settings: markerSettings)
            try MIDIWriter().write(result, to: url)
            saved = "Exported " + url.lastPathComponent
        } catch { message = "Export failed. \(error)" }
    }
}
