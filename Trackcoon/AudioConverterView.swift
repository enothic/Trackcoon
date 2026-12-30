import AppKit
import SwiftUI
import TrackcoonCore

/// Merge needs one session format. The converter can also preserve each source rate and depth.
struct OutputFormatEditor: View {
    @Binding var options: ConversionOptions
    let original: Bool
    var body: some View {
        Picker("Format", selection: $options.aiff) {
            Text("WAV / RF64").tag(false)
            Text("AIFF").tag(true)
        }
        Picker("Sample Rate", selection: $options.rate) {
            Text("Lowest").tag(ConversionOptions.Rate.lowest)
            Text("Highest").tag(ConversionOptions.Rate.highest)
            if original { Text("Original").tag(ConversionOptions.Rate.original) }
            Text("Custom").tag(ConversionOptions.Rate.fixed)
        }
        if options.rate == .fixed {
            Picker("Frequency", selection: $options.fixedRate) {
                ForEach([44100, 48000, 88200, 96000, 176400, 192000], id: \.self) { hz in
                    Text(String(format: "%g kHz", Double(hz) / 1000)).tag(hz)
                }
            }
        }
        Picker("Bit Depth", selection: $options.depth) {
            Text("Highest").tag(ConversionOptions.Depth.highest)
            Text("Lowest").tag(ConversionOptions.Depth.lowest)
            if original { Text("Original").tag(ConversionOptions.Depth.original) }
            Text("Custom").tag(ConversionOptions.Depth.fixed)
        }
        if options.depth == .fixed {
            Picker("Precision", selection: $options.fixedDepth) {
                ForEach(AudioDepth.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
        Picker("SRC Quality", selection: $options.quality) {
            ForEach(ConversionOptions.Quality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Picker("Dither", selection: $options.dither) {
            ForEach(ConversionOptions.Dither.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.help(
            "Automatic applies TPDF after resampling, gain adjustment or precision reduction to integer PCM. Float is never dithered."
        )
        Stepper(value: $options.gainDB, in: -60...0, step: 0.5) {
            Text(String(format: "Common Gain   %.1f dB", options.gainDB)).monospacedDigit()
        }.help("Applies equally to all files, including matching files.")
    }
}

struct AudioConverterView: View {
    @State private var clearing = false
    @AppStorage("converter.inspector") private var inspector = true
    @State private var clips: [AudioMap.Clip] = []
    @State private var roots: [URL] = []
    @State private var selected = Set<UUID>()
    @State private var options = ConversionOptions()
    @State private var preserve = true
    @State private var skip = false
    @State private var mono = false
    @State private var detect = true
    @State private var sides = [UUID: Int]()
    @State private var job: Task<Void, Never>?
    @State private var status = ""
    @State private var message = ""
    private var busy: Bool { job != nil }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Audio"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    private func add(_ urls: [URL]) {
        guard !busy else { return }
        status = "Reading audio…"
        let task = Task.detached(priority: .userInitiated) { try AudioMap.scan(urls, targets: []) }
        job = Task {
            defer {
                job = nil
                status = ""
            }
            do {
                let scan = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                try Task.checkCancellation()
                let known = Set(clips.map { $0.url.standardizedFileURL })
                let added = scan.clips.filter { !known.contains($0.url.standardizedFileURL) }
                if !added.isEmpty {
                    roots += urls
                    clips += added
                }
                if !scan.errors.isEmpty {
                    message = scan.errors.prefix(12).joined(separator: "\n")
                } else if added.isEmpty {
                    message = "No new WAV or AIFF files found."
                }
                if detect { await analyze(added) }
            } catch is CancellationError {} catch { message = error.localizedDescription }
        }
    }

    private func analyze(_ files: [AudioMap.Clip]) async {
        let stereo = files.filter { $0.metadata.channels == 2 }
        guard !stereo.isEmpty else { return }
        let ids = Dictionary(uniqueKeysWithValues: stereo.map { ($0.url, $0.id) })
        let access = roots.filter { $0.startAccessingSecurityScopedResource() }
        defer { access.forEach { $0.stopAccessingSecurityScopedResource() } }
        status = "Checking stereo…"
        await StereoAnalyzer().analyzeFiles(stereo.map(\.url)) { batch, count in
            status = "Stereo check \(count)/\(stereo.count)"
            for item in batch {
                if let id = ids[item.url] {
                    sides[id] = AudioRender.channel(item.report)
                    if let error = item.error { message = item.url.lastPathComponent + " — " + error }
                }
            }
        }
    }

    private func remove(_ ids: Set<UUID>) {
        clips.removeAll { ids.contains($0.id) }
        sides = sides.filter { !ids.contains($0.key) }
        selected.removeAll()
        if clips.isEmpty { roots.removeAll() }
    }

    /// Relative paths below this folder are retained when folder preservation is enabled.
    private var commonFolder: URL? {
        guard let first = clips.first else { return nil }
        var dir = first.url.deletingLastPathComponent()
        for root in roots {
            let folder = root.hasDirectoryPath ? root : root.deletingLastPathComponent()
            while dir.pathComponents.count > 1 && !folder.pathComponents.starts(with: dir.pathComponents) {
                dir.deleteLastPathComponent()
            }
        }
        return dir
    }

    private func convert() {
        guard !busy, let first = clips.first else { return }
        let base = commonFolder ?? first.url.deletingLastPathComponent()
        let name = (roots.count > 1 ? "Audio" : base.lastPathComponent) + "_converted"
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = base.deletingLastPathComponent()
        panel.message = "A new folder named “\(name)” will be created here. Originals are never replaced."
        panel.prompt = "Convert"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let target = parent.appendingPathComponent(name)
        // Snapshot the export plan before starting asynchronous work.
        let plan = clips, settings = options, channels = mono && detect ? sides : [:]
        let sources = roots + [parent], folders = preserve, omit = skip
        job = Task {
            defer {
                job = nil
                status = ""
            }
            let access = sources.filter { $0.startAccessingSecurityScopedResource() }
            defer { access.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                try await AudioRender.convert(
                    plan, mono: channels, to: target, options: settings, folders: folders, baseFolder: base,
                    skipMatching: omit
                ) { value in
                    await MainActor.run { status = value }
                }
                message = "Conversion complete.\n" + target.path
            } catch is CancellationError {} catch { message = error.localizedDescription }
        }
    }

    // MARK: - Conversion preview

    private struct Row: Identifiable {
        let clip: AudioMap.Clip
        let format: AudioFormat
        let action: String
        let match: Bool
        let candidate: Bool
        var id: UUID { clip.id }
    }

    private var rows: [Row] {
        guard let base = options.resolve(clips.map(\.metadata)) else { return [] }
        return clips.map { clip in
            let metadata = clip.metadata
            let target = AudioFormat(
                rate: options.rate == .original ? metadata.sampleRate : base.rate,
                depth: options.depth == .original ? AudioDepth(metadata) : base.depth, aiff: options.aiff)
            let candidate = detect && sides[clip.id] != nil
            let match = !(candidate && mono) && options.passthrough(metadata, target)
            let action =
                match
                ? (skip ? "Skip" : "Copy")
                : candidate && mono ? "To mono" : metadata.sampleRate != target.rate ? "Resample" : "Convert"
            return Row(clip: clip, format: target, action: action, match: match, candidate: candidate)
        }
    }

    private func table(_ files: [Row]) -> some View {
        Table(files, selection: $selected) {
            TableColumn("File Name") { row in
                Text(row.clip.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(row.clip.url.path)
            }.width(min: 120, ideal: 210)
            TableColumn("Channels") { row in
                Text(row.candidate ? "Mono?" : row.clip.metadata.channels == 1 ? "Mono" : "Stereo")
                    .foregroundStyle(row.candidate ? Color.orange : Color.primary)
            }.width(68)
            TableColumn("Source") { row in
                Text(
                    String(
                        format: "%gk · %@", Double(row.clip.metadata.sampleRate) / 1000,
                        AudioDepth(row.clip.metadata).rawValue))
            }.width(110)
            TableColumn("Duration") { row in
                let seconds = Int(row.clip.metadata.duration)
                Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
            }.width(64)
            TableColumn("Action") { row in
                Text(row.action).help(
                    row.format.label + (options.needsDither(row.clip.metadata, row.format) ? " · TPDF" : ""))
            }.width(82)
        }
        .monospacedDigit()
        .overlay {
            if files.isEmpty {
                AudioPlaceholder(detail: "WAV, RF64 and AIFF files or folders", choose: choose).disabled(busy)
            }
        }
        .onDeleteCommand { if !busy { remove(selected) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy else { return false }
            add(urls)
            return true
        }
    }

    // MARK: - Inspector and workspace

    private var settings: some View {
        Form {
            Section("Output Format") {
                OutputFormatEditor(options: $options, original: true)
            }
            Section("Processing") {
                Toggle("Detect false stereo", isOn: $detect)
                    .onChange(of: detect) { _, enabled in
                        if !enabled {
                            mono = false
                            sides.removeAll()
                        } else if !busy {
                            job = Task {
                                await analyze(clips)
                                job = nil
                                status = ""
                            }
                        }
                    }
                Toggle("Convert candidates (\(sides.count))", isOn: $mono).disabled(!detect)
                Toggle("Preserve subfolders", isOn: $preserve)
                Picker("Matching files", selection: $skip) {
                    Text("Copy").tag(false)
                    Text("Skip").tag(true)
                }
            }
        }
        .formStyle(.grouped)
        .inspectorColumnWidth(min: 285, ideal: 310, max: 430)
        .disabled(busy)
    }

    var body: some View {
        let files = rows
        let changed = files.filter { !$0.match }.count
        let invalid = files.contains { $0.format.aiff && $0.format.depth == .float }
        let labels = Set(files.map { $0.format.label })
        let size = files.reduce(0.0) { sum, row in
            if row.match && skip { return sum }
            let channels = row.candidate && mono ? 1 : row.clip.metadata.channels
            return sum + row.clip.metadata.duration * Double(row.format.rate)
                * Double(channels * row.format.depth.bits / 8)
        }
        VStack(spacing: 0) {
            table(files)
            Divider()
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(status).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop") { job?.cancel() }
                } else {
                    Text("\(clips.count) files · \(changed) to convert")
                    if size > 0 && size < Double(Int64.max) {
                        Text("≈ " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .foregroundStyle(.secondary).help("Estimated output audio size")
                    }
                    Spacer()
                    if invalid {
                        Text("Choose PCM for AIFF").foregroundStyle(.orange)
                    } else if let label = labels.first {
                        Text(labels.count == 1 ? label : "Multiple formats").foregroundStyle(.secondary)
                    }
                    Button("Convert…", action: convert).buttonStyle(.borderedProminent)
                        .disabled(files.isEmpty || invalid || (skip && changed == 0))
                }
            }.font(.callout).lineLimit(1).padding(10)
        }
        .inspector(isPresented: $inspector) { settings }
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            FileTools(
                busy: busy, hasSelection: !selected.isEmpty, hasFiles: !clips.isEmpty,
                add: choose, remove: { remove(selected) }, clear: { clearing = true })
            InspectorButton(presented: $inspector)
        }
        .navigationTitle("Audio Converter")
        .confirmClearList($clearing, message: "This clears the conversion list and per-file settings.") {
            remove(Set(clips.map(\.id)))
        }
        .alert("Audio Converter", isPresented: Binding(get: { !message.isEmpty }, set: { if !$0 { message = "" } })) {
            Button("OK") { message = "" }
        } message: {
            Text(message)
        }
    }
}
