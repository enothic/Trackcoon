import SwiftUI
import AppKit
import TrackcoonCore

struct AudioFileDrop: Equatable {
    let id = UUID()
    let files: [URL]
    let standalone: Bool
}

struct AudioWorkspace: View {
    let midiTargets: [AudioMap.Target]
    let songs: [TimelineEngine.Song]
    let offset: UInt64
    let apply: ([AudioMap.Clip]) -> Bool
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
            HStack {
                Picker("Timeline", selection: Binding(get: { useMIDI }, set: { linked = $0 })) {
                    Text("MIDI Setlist").tag(true)
                    Text("Audio Only").tag(false)
                }.pickerStyle(.segmented).frame(width: 290)
                Spacer()
                Text(useMIDI ? "Starts follow MIDI bars and gaps" : "Starts follow the longest WAV in each song").foregroundStyle(.secondary)
            }.padding(.horizontal).padding(.top, 12)
            ZStack {
                AudioMergeView(midiTargets: midiTargets, songs: songs, offset: offset, standalone: false, pendingDrop: pendingDrop, apply: apply)
                    .opacity(useMIDI ? 1 : 0).disabled(!useMIDI).allowsHitTesting(useMIDI).accessibilityHidden(!useMIDI)
                AudioMergeView(midiTargets: [], songs: [], offset: 0, standalone: true, pendingDrop: pendingDrop, apply: { _ in true })
                    .opacity(useMIDI ? 0 : 1).disabled(useMIDI).allowsHitTesting(!useMIDI).accessibilityHidden(useMIDI)
            }
        }
        // Both editors stay mounted. Only their common container accepts Finder drops.
        .dropDestination(for: URL.self) { urls, _ in receive(urls) }
        .navigationTitle("Audio Merge")
    }
}

struct AudioMergeView: View {
    let midiTargets: [AudioMap.Target]
    let songs: [TimelineEngine.Song]
    let offset: UInt64
    let standalone: Bool
    let pendingDrop: AudioFileDrop?
    let apply: ([AudioMap.Clip]) -> Bool
    @State private var audioSongs: [AudioMap.Target] = []
    @State private var gap = 0.0
    @State private var reports: [URL: StereoReport] = [:]
    @State private var failed = Set<URL>()
    @State private var roots: [URL] = []
    @State private var analysis: Task<Void, Never>?
    @State private var exportJob: Task<Void, Never>?
    @State private var progress = ""
    @State private var extract = false
    @State private var newName = ""
    @State private var creating = false
    @State private var analysisToken = UUID()
    private var targets: [AudioMap.Target] { standalone ? audioSongs : midiTargets }
    private var busy: Bool { loading || exportJob != nil }
    private var candidates: [UUID: Int] {
        var values = [UUID: Int]()
        for c in clips { values[c.id] = AudioRender.channel(reports[c.url]) }
        return values
    }
    private func analyze() {
        analysis?.cancel()
        let token = UUID()
        analysisToken = token
        let sources = roots
        let urls = Set(clips.filter { $0.metadata.channels == 2 }.map(\.url))
        guard !urls.isEmpty else { analysis = nil; progress = ""; return }
        progress = "Checking stereo…"
        analysis = Task {
            let scopes = sources.filter { $0.startAccessingSecurityScopedResource() }
            defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
            await StereoAnalyzer().analyzeFiles(Array(urls)) { results, completed in
                guard token == analysisToken, !Task.isCancelled else { return }
                progress = "Stereo check \(completed)/\(urls.count)"
                for item in results {
                    reports[item.url] = item.report
                    if item.report != nil { failed.remove(item.url) }
                    else { failed.insert(item.url) }
                }
            }
            if token == analysisToken { analysis = nil; progress = "" }
        }
    }
    private func newSong(_ name: String) -> UUID {
        let id = UUID()
        audioSongs.append(.init(id: id, filename: name, name: name))
        return id
    }
    private func automaticSong(_ url: URL, urls: [URL]) -> UUID {
        let parent = url.deletingLastPathComponent()
        let root = urls.filter { $0.hasDirectoryPath && url.pathComponents.starts(with: $0.pathComponents) }.max { $0.pathComponents.count < $1.pathComponents.count }
        var name = root?.lastPathComponent ?? parent.lastPathComponent
        // A numbered stem folder or a folder matching the filename prefix identifies a song.
        if let root, parent.pathComponents.count > root.pathComponents.count {
            let sub = parent.pathComponents[root.pathComponents.count]
            if sub.first?.isNumber == true || url.lastPathComponent.hasPrefix(sub + " - ") { name = sub }
        }
        return audioSongs.first(where: { $0.name == name })?.id ?? newSong(name)
    }
    private var positions: [UUID: Double]? {
        if standalone { return AudioRender.starts(order: targets.map(\.id), clips: clips, gap: gap) }
        var linked = songs
        for i in linked.indices { linked[i].audio = clips.filter { $0.target == targets[i].id } }
        guard let session = try? TimelineEngine().build(linked, initialOffset: offset) else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(targets.map(\.id), session.positions.map(\.startSeconds)))
    }
    private func export() {
        guard let starts = positions else { notice = "Check song boundaries."; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export WAVs"
        panel.message = "A new Audio Merge folder will be created here. Each track ends at its last linked WAV. \(extract ? candidates.count : 0) files will be reduced to mono."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let sources = roots + [parent], inputs = clips, mono = extract ? candidates : [:]
        exportJob = Task {
            defer { exportJob = nil; progress = "" }
            let scopes = sources.filter { $0.startAccessingSecurityScopedResource() }
            defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                try await AudioRender.export(inputs, starts: starts, mono: mono, to: parent.appendingPathComponent("Audio Merge")) { text in
                    await MainActor.run { progress = text }
                }
                notice = "Export complete.\n" + parent.appendingPathComponent("Audio Merge").path
            } catch is CancellationError { } catch { notice = error.localizedDescription }
        }
    }

    @State private var clips: [AudioMap.Clip] = []
    @State private var forced: UUID?
    @State private var selected = Set<UUID>()
    @State private var preview = false
    @State private var notice = ""
    @State private var loading = false
    @State private var known = Set<UUID>()
    @State private var worker: Task<AudioMap.Scan, Error>?

    private func scan(_ urls: [URL]) {
        guard !busy else { return }
        loading = true
        let list = targets, target = forced
        roots.append(contentsOf: urls)
        let job = Task.detached(priority: .userInitiated) { try AudioMap.scan(urls, targets: list, forced: target) }
        worker = job
        Task {
            defer { loading = false; worker = nil }
            do {
                let batch = try await job.value
                var added = 0
                for var item in batch.clips {
                    if standalone && target == nil { item.target = automaticSong(item.url, urls: urls) }
                    if clips.contains(where: { $0.url.standardizedFileURL == item.url.standardizedFileURL && ($0.target == item.target || target == nil) }) { continue }
                    clips.append(item)
                    added += 1
                }
                analyze()
                if !batch.errors.isEmpty { notice = "Skipped \(batch.errors.count) unreadable items.\n" + batch.errors.prefix(8).joined(separator: "\n") }
                else if added == 0 { notice = "No new WAV files found." }
                preview = false
            } catch is CancellationError { }
            catch { notice = error.localizedDescription }
        }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Link WAVs"
        if panel.runModal() == .OK { scan(panel.urls) }
    }
    private func title(_ item: AudioMap.Target) -> String {
        item.filename == item.name ? item.name : item.filename + " · " + item.name
    }
    private func songPicker(_ value: Binding<UUID?>, empty: String) -> some View {
        Picker("Song", selection: value) {
            Text(empty).tag(nil as UUID?)
            ForEach(Array(targets.enumerated()), id: \.element.id) { index, item in
                Text("\(index + 1). \(title(item))").tag(Optional(item.id))
            }
        }.labelsHidden()
    }
    private var conflicts: Set<UUID> {
        let linked = clips.filter { $0.target != nil }
        let groups = Dictionary(grouping: linked) { ($0.target?.uuidString ?? "") + "/" + $0.key }
        return Set(groups.values.filter { $0.count > 1 }.flatMap { $0.map(\.id) })
    }
    private var issues: Set<UUID> {
        conflicts.union(clips.filter { $0.target == nil || $0.key.isEmpty }.map(\.id))
    }
    private var controls: some View {
        HStack {
            if standalone {
                Button("New Song…", systemImage: "plus") { newName = ""; creating = true }
                Menu("Order") {
                    ForEach(Array(audioSongs.enumerated()), id: \.element.id) { i, t in
                        Menu("\(i + 1). \(t.name)") {
                            Button("Move Up") { audioSongs.swapAt(i, i-1) }.disabled(i == 0)
                            Button("Move Down") { audioSongs.swapAt(i, i+1) }.disabled(i+1 == audioSongs.count)
                            Button("Remove Empty Song") { audioSongs.remove(at: i); if forced == t.id { forced = nil } }
                                .disabled(clips.contains { $0.target == t.id })
                        }
                    }
                }.fixedSize().disabled(audioSongs.isEmpty)
                Stepper(String(format: "Gap %.1f s", gap), value: $gap, in: 0...3600, step: 0.5).fixedSize()
            } else { Text("\(targets.count) MIDI songs").font(.headline) }
            Spacer()
            Picker("View", selection: $preview) {
                Text("Files").tag(false)
                Text("Track Map").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
        }.padding()
    }
    private var imports: some View {
        HStack {
            Text("Import to")
            songPicker($forced, empty: standalone ? "From Folder" : "Auto Match").frame(width: 220)
            Button("Add WAVs…", systemImage: "plus", action: choose)
            Spacer()
            if !selected.isEmpty {
                Menu("Assign \(selected.count) to…") {
                    ForEach(Array(targets.enumerated()), id: \.element.id) { i, t in
                        Button("\(i + 1). \(title(t))") {
                            for j in clips.indices where selected.contains(clips[j].id) { clips[j].target = t.id }
                        }
                    }
                }.fixedSize()
                Button("Unlink") { clips.removeAll { selected.contains($0.id) }; selected.removeAll(); failed.formIntersection(clips.map(\.url)); analyze() }
            }
            Button("Clear Links") { clips = []; selected = []; roots = []; reports = [:]; failed = []; forced = nil; audioSongs = []; analyze() }.disabled(clips.isEmpty)
        }.disabled(loading).padding(.horizontal).padding(.bottom, 10)
    }
    private var files: some View {
        let bad = issues
        return Table(clips, selection: $selected) {
            TableColumn("Source WAV") { c in
                HStack {
                    if bad.contains(c.id) { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text(c.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(c.url.path)
                }
            }.width(min: 155, ideal: 220)
            TableColumn("MIDI Song") { c in
                songPicker(Binding(get: { c.target }, set: { value in
                    if let i = clips.firstIndex(where: { $0.id == c.id }) { clips[i].target = value }
                }), empty: "Unassigned")
            }.width(170)
            TableColumn("Output Track") { c in
                TextField("Name", text: Binding(get: { c.lane }, set: { value in
                    if let i = clips.firstIndex(where: { $0.id == c.id }) { clips[i].lane = value }
                })).textFieldStyle(.plain)
            }.width(min: 115, ideal: 155)
            TableColumn("Stereo Check") { c in
                if c.metadata.channels == 1 { Text("Mono").foregroundStyle(.secondary) }
                else if let report = reports[c.url] {
                    let info = AudioItem(id: c.url, report: report, error: nil)
                    let candidate = AudioRender.channel(report) != nil
                    Text(info.analysis).foregroundStyle(candidate ? Color.accentColor : Color.primary)
                        .help(info.detail + " · " + info.suggestion)
                } else { Text(failed.contains(c.url) ? "Read Error" : "Checking…") }
            }.width(120)
            TableColumn("Format") { c in
                Text(String(format: "%gk / %d / %@", Double(c.metadata.sampleRate)/1000, c.metadata.bitDepth, c.metadata.channels == 1 ? "M" : "ST"))
            }.width(106)
            TableColumn("Duration") { c in Text(String(format: "%.3f s", c.metadata.duration)).monospacedDigit() }.width(88)
        }.overlay {
            if clips.isEmpty && !loading {
                ContentUnavailableView("Drop WAVs or folders here", systemImage: "waveform", description: Text(standalone ? "Drop one folder per song or use New Song to assign files manually." : "Match by song name or number, or choose one song before importing."))
            }
        }
    }
    private var matrix: some View {
        let groups = Dictionary(grouping: clips, by: \.key)
        let keys = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var mapped = songs
        for i in mapped.indices { mapped[i].audio = clips.filter { $0.target == targets[i].id } }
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
                        Text("Bars · extra for WAV")
                        ForEach(mapped.indices, id: \.self) { i in
                            let p = timeline.positions[i]
                            let bars = p.endBar - p.startBar
                            let extra = bars - mapped[i].analysis.bars
                            Text(extra > 0 ? "\(bars) (+\(extra))" : "\(bars)").foregroundStyle(extra > 0 ? Color.accentColor : Color.primary)
                        }
                    }
                }
                Divider()
                ForEach(keys, id: \.self) { k in
                    GridRow {
                        Text(groups[k]?.first?.lane ?? "")
                        ForEach(targets, id: \.id) { t in
                            let found = groups[k]?.filter { $0.target == t.id } ?? []
                            if found.count > 1 { Text("Conflict").foregroundStyle(.orange) }
                            else if let file = found.first { Text(file.metadata.channels == 1 || (extract && AudioRender.channel(reports[file.url]) != nil) ? "Mono" : "Stereo").help(file.url.path) }
                            else { Text("—").foregroundStyle(.secondary) }
                        }
                    }
                }
            }.monospacedDigit().padding()
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    var body: some View {
        VStack(spacing: 0) {
            controls.disabled(busy)
            if !preview { imports.disabled(busy || (!standalone && targets.isEmpty)) }
            Divider()
            if !standalone && targets.isEmpty {
                ContentUnavailableView("No MIDI songs", systemImage: "music.note.list", description: Text("Add songs in MIDI Merge or select Audio Only above."))
            } else if preview { matrix } else { files.disabled(busy) }
            Divider()
            HStack {
                if loading { ProgressView().controlSize(.small); Text("Reading WAV headers…") }
                else {
                    Text("\(clips.count) WAVs · \(Set(clips.map(\.key)).count) tracks")
                    if !issues.isEmpty { Text("\(issues.count) unresolved · Check songs and duplicate track names").foregroundStyle(.orange) }
                    else if preview { Text("—  No file").foregroundStyle(.secondary) }
                }
                Spacer()
                if busy { Button("Stop") { worker?.cancel(); exportJob?.cancel() } }
                if !standalone {
                    Button("Apply Links") {
                        if apply(clips) { notice = "Links applied to MIDI Merge." } else { notice = "Unable to build the timeline. Check song boundaries." }
                    }.disabled(busy || !issues.isEmpty || targets.isEmpty)
                }
                Button("Export WAVs…") { export() }
                    .buttonStyle(.borderedProminent).disabled(busy || analysis != nil || clips.isEmpty || !issues.isEmpty || !failed.isEmpty)
            }.padding(.horizontal).padding(.top, 10)
            HStack {
                Toggle("Convert mono candidates (\(candidates.count))", isOn: $extract).disabled(busy)
                    .help("Dual and dithered mono use left. Panned mono uses the louder channel. Other stereo is preserved.")
                Spacer()
                if !failed.isEmpty { Button("Retry \(failed.count) failed checks") { analyze() }.disabled(busy) }
                if analysis != nil || exportJob != nil { ProgressView().controlSize(.small); Text(progress) }
            }.padding()
        }
        .frame(minWidth: 840, idealWidth: 960, minHeight: 470, idealHeight: 610)
        .onChange(of: midiTargets.map(\.id), initial: true) { _, ids in
            guard !standalone else { return }
            let current = Set(ids)
            if let forced, !current.contains(forced) { self.forced = nil }
            clips.removeAll { clip in clip.target.map { !current.contains($0) } ?? false }
            for i in songs.indices where !known.contains(targets[i].id) {
                for var clip in songs[i].audio {
                    clip.id = UUID()
                    clip.target = targets[i].id
                    clips.append(clip)
                }
            }
            known = current
            failed.formIntersection(clips.map(\.url))
            analyze()
        }
        .alert("New Song", isPresented: $creating) {
            TextField("Song name", text: $newName)
            Button("Cancel", role: .cancel) { }
            Button("Add") { forced = newSong(newName.trimmingCharacters(in: .whitespacesAndNewlines)); preview = false }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onChange(of: pendingDrop) { _, request in
            guard let request, request.standalone == standalone else { return }
            guard !busy else { notice = "Wait for the current import or export to finish, then drop the files again."; return }
            scan(request.files)
        }
        .alert("Audio Merge", isPresented: Binding(get: { !notice.isEmpty }, set: { if !$0 { notice = "" } })) {
            Button("OK") { notice = "" }
        } message: { Text(notice) }
    }
}
