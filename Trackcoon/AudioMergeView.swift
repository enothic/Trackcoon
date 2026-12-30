import SwiftUI
import AppKit
import TrackcoonCore

struct AudioFileDrop: Equatable {
    let id = UUID()
    let files: [URL]
    let standalone: Bool
}

/// Owns both editing sessions and one inspector so switching modes only swaps its contents.
struct AudioWorkspace: View {
    let openMIDI: () -> Void
    private var timeline: Binding<Bool> {
        Binding(get: { useMIDI }, set: { linked = $0 })
    }
    let midiTargets: [AudioMap.Target]
    let songs: [TimelineEngine.Song]
    let offset: UInt64
    let apply: ([AudioMap.Clip]) -> Bool
    @AppStorage("merge.inspector") private var inspector = true
    @State private var midiEditor = MergeEditor()
    @State private var audioEditor = MergeEditor()
    @State private var linked: Bool?
    @State private var pendingDrop: AudioFileDrop?
    private var useMIDI: Bool { linked ?? !midiTargets.isEmpty }
    private func receive(_ urls: [URL]) -> Bool {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty, !useMIDI || !midiTargets.isEmpty else { return false }
        pendingDrop = AudioFileDrop(files: files, standalone: !useMIDI)
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                AudioMergeView(
                    openMIDI: openMIDI, timeline: timeline, inspector: $inspector, editor: midiEditor,
                    midiTargets: midiTargets, songs: songs, offset: offset, standalone: false, pendingDrop: pendingDrop,
                    apply: apply
                )
                .opacity(useMIDI ? 1 : 0).disabled(!useMIDI).allowsHitTesting(useMIDI).accessibilityHidden(!useMIDI)
                AudioMergeView(
                    openMIDI: openMIDI, timeline: timeline, inspector: $inspector, editor: audioEditor, midiTargets: [],
                    songs: [], offset: 0, standalone: true, pendingDrop: pendingDrop, apply: { _ in true }
                )
                .opacity(useMIDI ? 0 : 1).disabled(useMIDI).allowsHitTesting(!useMIDI).accessibilityHidden(useMIDI)
            }
        }

        // Both editors stay mounted. Only their common container accepts Finder drops.
        .dropDestination(for: URL.self) { urls, _ in return receive(urls) }
        .navigationTitle("Audio Merge")
        .inspector(isPresented: $inspector) {
            MergeSettings(editor: useMIDI ? midiEditor : audioEditor, standalone: !useMIDI, midiTargets: midiTargets)
                .id(useMIDI)
                .inspectorColumnWidth(min: 285, ideal: 310, max: 430)
        }
    }
}

/// Per-mode state shared by the table and inspector. MIDI links and audio-only assignments stay independent.
@Observable private final class MergeEditor {
    var audioSongs: [AudioMap.Target] = []
    var gap = 0.0
    var reports: [URL: StereoReport] = [:]
    var exportJob: Task<Void, Never>?
    var extract = false
    var newName = ""
    var creating = false
    var output = ConversionOptions()
    var clips: [AudioMap.Clip] = []
    var forced: UUID?
    var selected = Set<UUID>()
    var preview = false
    var loading = false
}

private protocol MergeContext: View {
    var editor: MergeEditor { get }
    var standalone: Bool { get }
    var midiTargets: [AudioMap.Target] { get }
}

private extension MergeContext {
    var targets: [AudioMap.Target] { standalone ? editor.audioSongs : midiTargets }
    var busy: Bool { editor.loading || editor.exportJob != nil }
    var candidates: [UUID: Int] {
        var values = [UUID: Int]()
        for c in editor.clips { values[c.id] = AudioRender.channel(editor.reports[c.url]) }
        return values
    }

    func title(_ item: AudioMap.Target) -> String {
        item.filename == item.name ? item.name : item.filename + " · " + item.name
    }

    func songPicker(_ value: Binding<UUID?>, empty: String) -> some View {
        Picker("Song", selection: value) {
            Text(empty).tag(nil as UUID?)
            ForEach(Array(targets.enumerated()), id: \.element.id) { index, item in
                Text("\(index + 1). \(title(item))").tag(Optional(item.id))
            }
        }.labelsHidden()
    }

    var unavailable: Bool { !standalone && targets.isEmpty }
}

// MARK: - Inspector

private struct MergeSettings: MergeContext {
    @Bindable var editor: MergeEditor
    let standalone: Bool
    let midiTargets: [AudioMap.Target]

    var body: some View {
        Form {
            Section("Import to") {
                songPicker($editor.forced, empty: standalone ? "From Folder" : "Auto Match")
                    .disabled(unavailable)
                if !editor.selected.isEmpty && !editor.preview {
                    Menu("Assign \(editor.selected.count) to…") {
                        ForEach(Array(targets.enumerated()), id: \.element.id) { i, t in
                            Button("\(i + 1). \(title(t))") {
                                for j in editor.clips.indices where editor.selected.contains(editor.clips[j].id) {
                                    editor.clips[j].target = t.id
                                }
                            }
                        }
                    }.fixedSize()
                }
            }
            Section {
                if standalone {
                    Button("New Song…", systemImage: "plus") {
                        editor.newName = ""
                        editor.creating = true
                    }
                    Menu("Order") {
                        ForEach(Array(editor.audioSongs.enumerated()), id: \.element.id) { i, t in
                            Menu("\(i + 1). \(t.name)") {
                                Button("Move Up") { editor.audioSongs.swapAt(i, i - 1) }.disabled(i == 0)
                                Button("Move Down") { editor.audioSongs.swapAt(i, i + 1) }.disabled(
                                    i + 1 == editor.audioSongs.count)
                                Button("Remove Empty Song") {
                                    editor.audioSongs.remove(at: i)
                                    if editor.forced == t.id { editor.forced = nil }
                                }
                                .disabled(editor.clips.contains { $0.target == t.id })
                            }
                        }
                    }.fixedSize().disabled(editor.audioSongs.isEmpty)
                    Stepper(String(format: "Gap %.1f s", editor.gap), value: $editor.gap, in: 0...3600, step: 0.5)
                        .monospacedDigit()
                } else {
                    Text("\(targets.count) MIDI songs")
                }
            } header: {
                Text("Timeline")
            } footer: {
                Text(standalone ? "Starts follow the longest file in each song." : "Starts follow MIDI bars and gaps.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Output Format") {
                OutputFormatEditor(options: $editor.output, original: false)
            }
            Section("Processing") {
                Toggle("Convert mono candidates (\(candidates.count))", isOn: $editor.extract)
                    .help("Dual and dithered mono use left. Panned mono uses the louder channel.")
            }
        }
        .formStyle(.grouped)
        .contentMargins(.vertical, 12, for: .scrollContent)
        .disabled(busy)
    }

}

// MARK: - Audio import, analysis and export

private struct AudioMergeView: MergeContext {
    let openMIDI: () -> Void
    @Binding var timeline: Bool
    @Binding var inspector: Bool
    @Bindable var editor: MergeEditor
    private var active: Bool { timeline != standalone }
    let midiTargets: [AudioMap.Target]
    let songs: [TimelineEngine.Song]
    let offset: UInt64
    let standalone: Bool
    let pendingDrop: AudioFileDrop?
    let apply: ([AudioMap.Clip]) -> Bool
    @State private var failed = Set<URL>()
    @State private var roots: [URL] = []
    @State private var analysis: Task<Void, Never>?
    @State private var progress = ""
    @State private var analysisToken = UUID()
    private func analyze() {
        analysis?.cancel()
        // Cancellation is cooperative. Ignore callbacks from scans that no longer describe the current clips.
        let token = UUID()
        analysisToken = token
        let sources = roots
        let urls = Set(editor.clips.filter { $0.metadata.channels == 2 }.map(\.url))
        guard !urls.isEmpty else {
            analysis = nil
            progress = ""
            return
        }
        progress = "Checking stereo…"
        analysis = Task {
            let scopes = sources.filter { $0.startAccessingSecurityScopedResource() }
            defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
            await StereoAnalyzer().analyzeFiles(Array(urls)) { results, completed in
                guard token == analysisToken, !Task.isCancelled else { return }
                progress = "Stereo check \(completed)/\(urls.count)"
                for item in results {
                    editor.reports[item.url] = item.report
                    if item.report != nil { failed.remove(item.url) } else { failed.insert(item.url) }
                }
            }
            if token == analysisToken {
                analysis = nil
                progress = ""
            }
        }
    }

    private func newSong(_ name: String) -> UUID {
        let id = UUID()
        editor.audioSongs.append(.init(id: id, filename: name, name: name))
        return id
    }

    private func automaticSong(_ url: URL, urls: [URL]) -> UUID {
        let parent = url.deletingLastPathComponent()
        let root = urls.filter { $0.hasDirectoryPath && url.pathComponents.starts(with: $0.pathComponents) }.max {
            $0.pathComponents.count < $1.pathComponents.count
        }

        var name = root?.lastPathComponent ?? parent.lastPathComponent
        // A numbered stem folder or a folder matching the filename prefix identifies a song.
        if let root, parent.pathComponents.count > root.pathComponents.count {
            let sub = parent.pathComponents[root.pathComponents.count]
            if sub.first?.isNumber == true || url.lastPathComponent.hasPrefix(sub + " - ") { name = sub }
        }
        return editor.audioSongs.first(where: { $0.name == name })?.id ?? newSong(name)
    }

    private var positions: [UUID: Double]? {
        if standalone { return AudioRender.starts(order: targets.map(\.id), clips: editor.clips, gap: editor.gap) }
        var linked = songs
        for i in linked.indices { linked[i].audio = editor.clips.filter { $0.target == targets[i].id } }
        guard let session = try? TimelineEngine().build(linked, initialOffset: offset) else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(targets.map(\.id), session.positions.map(\.startSeconds)))
    }

    private var resolved: AudioFormat? { editor.output.resolve(editor.clips.map(\.metadata)) }
    private func export() {
        guard let starts = positions else {
            notice = "Check song boundaries."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Audio"
        panel.message =
            "A new Audio Merge folder will be created here. Each track ends at its last linked file. \(editor.extract ? candidates.count : 0) files will be reduced to mono."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let sources = roots + [parent], inputs = editor.clips, mono = editor.extract ? candidates : [:]
        editor.exportJob = Task {
            defer {
                editor.exportJob = nil
                progress = ""
            }
            let scopes = sources.filter { $0.startAccessingSecurityScopedResource() }
            defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                try await AudioRender.export(
                    inputs, starts: starts, mono: mono, to: parent.appendingPathComponent("Audio Merge"),
                    options: editor.output
                ) { text in
                    await MainActor.run { progress = text }
                }
                notice = "Export complete.\n" + parent.appendingPathComponent("Audio Merge").path
            } catch is CancellationError {} catch { notice = error.localizedDescription }
        }
    }

    @State private var notice = ""
    @State private var known = Set<UUID>()
    @State private var worker: Task<AudioMap.Scan, Error>?

    private func scan(_ urls: [URL]) {
        guard !busy else { return }
        editor.loading = true
        let list = targets, target = editor.forced
        roots.append(contentsOf: urls)
        let job = Task.detached(priority: .userInitiated) { try AudioMap.scan(urls, targets: list, forced: target) }
        worker = job
        Task {
            defer {
                editor.loading = false
                worker = nil
            }
            do {
                let batch = try await job.value
                var added = 0
                for var item in batch.clips {
                    if standalone && target == nil { item.target = automaticSong(item.url, urls: urls) }
                    if editor.clips.contains(where: {
                        $0.url.standardizedFileURL == item.url.standardizedFileURL
                            && ($0.target == item.target || target == nil)
                    }) {
                        continue
                    }
                    editor.clips.append(item)
                    added += 1
                }
                analyze()
                if !batch.errors.isEmpty {
                    notice =
                        "Skipped \(batch.errors.count) unreadable items.\n"
                        + batch.errors.prefix(8).joined(separator: "\n")
                } else if added == 0 {
                    notice = "No new audio files found."
                }
                editor.preview = false
            } catch is CancellationError {} catch { notice = error.localizedDescription }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Link Audio"
        if panel.runModal() == .OK { scan(panel.urls) }
    }

    private var conflicts: Set<UUID> {
        let linked = editor.clips.filter { $0.target != nil }
        let groups = Dictionary(grouping: linked) { ($0.target?.uuidString ?? "") + "/" + $0.key }
        return Set(groups.values.filter { $0.count > 1 }.flatMap { $0.map(\.id) })
    }

    private var issues: Set<UUID> {
        conflicts.union(editor.clips.filter { $0.target == nil || $0.key.isEmpty }.map(\.id))
    }

    private func unlink() {
        guard !busy, !editor.preview else { return }
        editor.clips.removeAll { editor.selected.contains($0.id) }
        editor.selected.removeAll()
        failed.formIntersection(editor.clips.map(\.url))
        analyze()
    }

    @State private var clearing = false
    private func clearFiles() {
        editor.clips = []
        editor.selected = []
        roots = []
        editor.reports = [:]
        failed = []
        editor.forced = nil
        editor.audioSongs = []
        editor.preview = false
        analyze()
    }

    // MARK: - Toolbar and track views

    @ToolbarContentBuilder private var tools: some CustomizableToolbarContent {
        if active {
            ToolbarItem(id: "timeline", placement: .principal) {
                Picker("Timeline", selection: $timeline) {
                    Text("MIDI Setlist").tag(true)
                    Text("Audio Only").tag(false)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if #available(macOS 26, *) {
                ToolbarSpacer(.fixed, placement: .principal)
            }
            FileTools(
                busy: busy || unavailable, hasSelection: !editor.preview && !editor.selected.isEmpty,
                hasFiles: !editor.clips.isEmpty, add: choose, remove: unlink, clear: { clearing = true })
            if #available(macOS 26, *) {
                ToolbarSpacer(.fixed, placement: .principal)
            }
            ToolbarItem(id: "view", placement: .principal) {
                Picker("View", selection: $editor.preview) {
                    Label("Files", systemImage: "list.bullet").tag(false).help("Files")
                    Label("Track Map", systemImage: "square.grid.3x3").tag(true).help("Track Map")
                }
                .pickerStyle(.segmented)
                .labelStyle(.iconOnly)
                .labelsHidden()
                .disabled(busy || unavailable)
            }
            InspectorButton(presented: $inspector)
        }
    }

    private var files: some View {
        let bad = issues
        return Table(editor.clips, selection: $editor.selected) {
            TableColumn("Source Audio") { c in
                HStack {
                    if bad.contains(c.id) { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text(c.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(c.url.path)
                }
            }.width(min: 155, ideal: 220)
            TableColumn("MIDI Song") { c in
                songPicker(
                    Binding(
                        get: { c.target },
                        set: { value in
                            if let i = editor.clips.firstIndex(where: { $0.id == c.id }) {
                                editor.clips[i].target = value
                            }
                        }), empty: "Unassigned")
            }.width(170)
            TableColumn("Output Track") { c in
                TextField(
                    "Name",
                    text: Binding(
                        get: { c.lane },
                        set: { value in
                            if let i = editor.clips.firstIndex(where: { $0.id == c.id }) {
                                editor.clips[i].lane = value
                            }
                        })
                ).textFieldStyle(.plain)
            }.width(min: 115, ideal: 155)
            TableColumn("Stereo Check") { c in
                if c.metadata.channels == 1 {
                    Text("Mono").foregroundStyle(.secondary)
                } else if let report = editor.reports[c.url] {
                    let info = AudioItem(id: c.url, report: report, error: nil)
                    let candidate = AudioRender.channel(report) != nil
                    Text(info.analysis).foregroundStyle(candidate ? Color.accentColor : Color.primary)
                        .help(info.detail + " · " + info.suggestion)
                } else {
                    Text(failed.contains(c.url) ? "Read Error" : "Checking…")
                }
            }.width(120)
            TableColumn("Format") { c in
                Text(
                    String(
                        format: "%gk / %d / %@", Double(c.metadata.sampleRate) / 1000, c.metadata.bitDepth,
                        c.metadata.channels == 1 ? "M" : "ST"))
            }.width(106)
            TableColumn("Duration") { c in Text(String(format: "%.3f s", c.metadata.duration)).monospacedDigit() }
                .width(88)
        }.overlay {
            if editor.clips.isEmpty && !editor.loading {
                AudioPlaceholder(
                    detail: standalone
                        ? "Drop one folder per song or use New Song in the inspector."
                        : "Match by song name or number, or choose a song in the inspector.", choose: choose)
            }
        }
    }

    /// Preview the output lanes across songs without changing the order of the imported clips.
    private var matrix: some View {
        let groups = Dictionary(grouping: editor.clips, by: \.key)
        let keys = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var mapped = songs
        for i in mapped.indices { mapped[i].audio = editor.clips.filter { $0.target == targets[i].id } }
        let timeline = standalone ? nil : try? TimelineEngine().build(mapped, initialOffset: offset)
        let times = positions ?? [:]
        return ScrollView([.vertical, .horizontal]) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                GridRow {
                    Text("Output Track").frame(minWidth: 140, alignment: .leading)
                    ForEach(targets, id: \.id) { t in Text(t.filename).help(t.name) }
                }.font(.headline)
                if standalone {
                    GridRow {
                        Text("Start Time")
                        ForEach(targets, id: \.id) { t in Text(String(format: "%.3f s", times[t.id] ?? 0)) }
                    }
                }
                if let timeline {
                    GridRow {
                        Text("Start Bar")
                        ForEach(mapped.indices, id: \.self) { i in Text(String(timeline.positions[i].startBar)) }
                    }
                    GridRow {
                        Text("Bars · extra for audio")
                        ForEach(mapped.indices, id: \.self) { i in
                            let p = timeline.positions[i]
                            let bars = p.endBar - p.startBar
                            let extra = bars - mapped[i].analysis.bars
                            Text(extra > 0 ? "\(bars) (+\(extra))" : "\(bars)").foregroundStyle(
                                extra > 0 ? Color.accentColor : Color.primary)
                        }
                    }
                }
                Divider()
                ForEach(keys, id: \.self) { k in
                    GridRow {
                        Text(groups[k]?.first?.lane ?? "")
                        ForEach(targets, id: \.id) { t in
                            let found = groups[k]?.filter { $0.target == t.id } ?? []
                            if found.count > 1 {
                                Text("Conflict").foregroundStyle(.orange)
                            } else if let file = found.first {
                                Text(
                                    file.metadata.channels == 1
                                        || (editor.extract && AudioRender.channel(editor.reports[file.url]) != nil)
                                        ? "Mono" : "Stereo"
                                ).help(file.url.path)
                            } else {
                                Text("—").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }.monospacedDigit().padding()
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    var body: some View {
        VStack(spacing: 0) {
            if unavailable {
                ContentUnavailableView {
                    Label("No MIDI songs", systemImage: "music.note.list")
                } description: {
                    Text("Add songs in MIDI Merge or select Audio Only above.")
                } actions: {
                    Button("Go to MIDI Merge", action: openMIDI).controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if editor.preview {
                matrix
            } else {
                files.disabled(busy).onDeleteCommand(perform: unlink)
            }
            Divider()
            HStack {
                if analysis != nil || editor.exportJob != nil {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(1)
                } else if editor.loading {
                    ProgressView().controlSize(.small)
                    Text("Reading audio headers…")
                } else {
                    Text("\(editor.clips.count) files · \(Set(editor.clips.map(\.key)).count) tracks")
                    if !issues.isEmpty {
                        Text("\(issues.count) unresolved").help("Check song assignments and duplicate track names")
                            .foregroundStyle(.orange)
                    } else if editor.preview {
                        Text("—  No file").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if busy {
                    Button("Stop") {
                        worker?.cancel()
                        editor.exportJob?.cancel()
                    }
                }
                if !standalone {
                    Button("Apply Links") {
                        if apply(editor.clips) {
                            notice = "Links applied to MIDI Merge."
                        } else {
                            notice = "Unable to build the timeline. Check song boundaries."
                        }
                    }.disabled(busy || !issues.isEmpty || targets.isEmpty)
                }
                if !failed.isEmpty { Button("Retry \(failed.count) failed checks") { analyze() }.disabled(busy) }
                if let format = resolved {
                    if format.aiff && format.depth == .float {
                        Text("Choose PCM for AIFF").foregroundStyle(.orange)
                    } else {
                        Text(format.label).monospacedDigit()
                    }
                }
                Button("Export Audio…") { export() }
                    .buttonStyle(.borderedProminent).disabled(
                        busy || analysis != nil || editor.clips.isEmpty || !issues.isEmpty || !failed.isEmpty
                            || (editor.output.aiff && resolved?.depth == .float))
            }.font(.callout).lineLimit(1).padding(10)
        }
        .confirmClearList($clearing, message: "This clears the audio list and its assignments.", action: clearFiles)
        .toolbar(removing: .sidebarToggle)
        .toolbar { tools }
        .onChange(of: midiTargets.map(\.id), initial: true) { _, ids in
            guard !standalone else { return }
            let current = Set(ids)
            if let forced = editor.forced, !current.contains(forced) { editor.forced = nil }
            editor.clips.removeAll { clip in clip.target.map { !current.contains($0) } ?? false }
            for i in songs.indices where !known.contains(targets[i].id) {
                for var clip in songs[i].audio {
                    clip.id = UUID()
                    clip.target = targets[i].id
                    editor.clips.append(clip)
                }
            }
            known = current
            failed.formIntersection(editor.clips.map(\.url))
            analyze()
        }
        .alert("New Song", isPresented: $editor.creating) {
            TextField("Song name", text: $editor.newName)
            Button("Cancel", role: .cancel) {}
            Button("Add") {
                editor.forced = newSong(editor.newName.trimmingCharacters(in: .whitespacesAndNewlines))
                editor.preview = false
            }
            .disabled(editor.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onChange(of: pendingDrop) { _, request in
            guard let request, request.standalone == standalone else { return }
            guard !busy else {
                notice = "Wait for the current import or export to finish, then drop the files again."
                return
            }
            scan(request.files)
        }
        .alert("Audio Merge", isPresented: Binding(get: { !notice.isEmpty }, set: { if !$0 { notice = "" } })) {
            Button("OK") { notice = "" }
        } message: {
            Text(notice)
        }
    }
}
