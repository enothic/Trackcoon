import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TrackcoonCore

struct AudioItem: Identifiable {
    let id: URL
    let report: StereoReport?
    let error: String?
    var name: String { id.lastPathComponent }
    var analysis: String {
        switch report?.kind {
        case .dualMono: "Dual Mono"
        case .ditheredMono: "Dithered Mono"
        case .pannedMono: "Panned Mono"
        case .nearMono: "Near Mono"
        case .leftOnly: "Left Only"
        case .rightOnly: "Right Only"
        case .mono: "Mono"
        case .silent: "Silent"
        case .inverted: "Inverted"
        case .delayed: "Delayed"
        case .stereo: "Stereo"
        case .uncertain: "Uncertain"
        case nil: "Read Error"
        }
    }
    var suggestion: String {
        switch report?.kind {
        case .dualMono, .ditheredMono: "Left"
        case .pannedMono: "Louder"
        case .mono, .silent, .stereo: "Keep"
        default: "Review"
        }
    }
    var format: String {
        guard let m = report?.metadata else { return "—" }
        let rate = String(format: "%g", Double(m.sampleRate) / 1000)
        return "\(rate)k / \(m.bitDepth)\(m.encoding == .float ? "f" : "") / \(m.channels == 1 ? "M" : "ST")"
    }
    var detail: String {
        guard let r = report else { return error ?? "Unavailable" }
        var parts = [String(format: "%.3f s", r.metadata.duration)]
        if let rms = r.differenceRMS, rms > 0 { parts.append(String(format: "L−R RMS %.2f dBFS", 20 * log10(rms))) }
        if let c = r.correlation { parts.append(String(format: "Correlation %.6f", c)) }
        if let p = r.residualPeak { parts.append(p == 0 ? "Null −∞ dBFS" : String(format: "Residual %.1f dBFS", 20 * log10(p))) }
        if let d = r.delayFrames { parts.append("R − L  \(d) samples") }
        if let t = r.metadata.timeReference { parts.append("BWF \(t)") }
        return parts.joined(separator: "   ·   ")
    }
}

@Observable private final class AudioBatch {
    var rows: [AudioItem] = []
    var choices: [URL: String] = [:]
    var status = ""
    var job: Task<Void, Never>?
    deinit { job?.cancel() }

    var rootsForExport: [URL] = []
    var failure: String?

    func export() {
        guard job == nil, !rows.isEmpty else { return }
        let roots = rootsForExport
        let bases = roots.map { $0.hasDirectoryPath ? $0 : $0.deletingLastPathComponent() }
        guard var base = bases.first?.standardizedFileURL else { return }
        for folder in bases {
            while base.pathComponents.count > 1 && !folder.standardizedFileURL.pathComponents.starts(with: base.pathComponents) {
                base.deleteLastPathComponent()
            }
        }
        let prefix = base.pathComponents
        let name = (prefix.count > 1 ? base.lastPathComponent : "Audio") + "_fixed"
        let plan = rows.map { item -> (URL, WAVMetadata?, WAVReader.MonoChannel?) in
            let action = choices[item.id] ?? item.suggestion
            let channel: WAVReader.MonoChannel?
            switch action {
            case "Left": channel = .left
            case "Right": channel = .right
            case "Louder":
                if item.report?.kind == .rightOnly { channel = .right }
                else { channel = (item.report?.levelDifferenceDB ?? 0) > 0 ? .right : .left }
            case "(L + R) / 2": channel = .average
            default: channel = nil
            }
            return (item.id, item.report?.metadata, channel)
        }
        let converted = plan.filter { $0.2 != nil }.count
        let panel = NSOpenPanel()
        panel.directoryURL = base.deletingLastPathComponent()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export All"
        panel.message = "Choose the parent folder for \(name). All scanned WAVs, including filtered rows: \(converted) to mono, \(plan.count - converted) copied unchanged (including Review and read errors). Existing folders will not be replaced."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        status = "Preparing export…"
        job = Task.detached(priority: .userInitiated) { [weak self] in
            let access = (roots + [parent]).filter { $0.startAccessingSecurityScopedResource() }
            defer { access.forEach { $0.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            let destination = parent.appendingPathComponent(name, isDirectory: true)
            let stage = parent.appendingPathComponent(".Trackcoon-" + UUID().uuidString, isDirectory: true)
            var current = name
            do {
                guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
                var published = false
                defer { if !published { try? fm.removeItem(at: stage) } }
                for (i, entry) in plan.enumerated() {
                    try Task.checkCancellation()
                    let (source, metadata, channel) = entry
                    current = source.lastPathComponent
                    await self?.progress("Exporting \(i+1) of \(plan.count) · \(current)")
                    let components = source.standardizedFileURL.pathComponents
                    guard components.starts(with: prefix), components.count > prefix.count else { throw CocoaError(.fileReadInvalidFileName) }
                    let target = components.dropFirst(prefix.count).reduce(stage) { $0.appendingPathComponent($1) }
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
                    if let channel {
                        let reader = try WAVReader(url: source)
                        guard reader.metadata == metadata else { throw CocoaError(.fileReadCorruptFile) }
                        try reader.exportMono(to: target, channel: channel)
                    } else {
                        try fm.copyItem(at: source, to: target)
                    }
                }
                try Task.checkCancellation()
                current = name
                try fm.moveItem(at: stage, to: destination)
                published = true
                await self?.finish("Exported \(plan.count) WAVs · \(converted) mono · \(name)")
            } catch is CancellationError { await self?.finish("Export stopped") }
            catch { await self?.exportError(current + " — " + error.localizedDescription) }
        }
    }
    private func exportError(_ text: String) { failure = text; finish("Export failed") }

    func start(_ roots: [URL]) {
        guard job == nil else { return }
        rootsForExport.append(contentsOf: roots)
        let existing = Set(rows.map { $0.id.standardizedFileURL.path })
        status = "Finding audio files…"
        job = Task.detached(priority: .userInitiated) { [weak self] in
            let scoped = roots.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            var seen = existing
            var files = [URL]()
            var skipped = 0
            func add(_ url: URL) {
                guard ["wav", "wave", "bwf"].contains(url.pathExtension.lowercased()),
                      seen.insert(url.standardizedFileURL.path).inserted else { return }
                files.append(url)
            }
            for root in roots {
                if Task.isCancelled { break }
                if (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    guard let iter = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in skipped += 1; return true }) else { skipped += 1; continue }
                    while let url = iter.nextObject() as? URL {
                        if Task.isCancelled { break }
                        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { add(url) }
                    }
                } else { add(root) }
            }
            let count = files.count
            files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            await self?.progress("Analyzing \(count) files…")
            await StereoAnalyzer().analyzeFiles(files) { [weak self] items, completed in
                guard let self, !Task.isCancelled else { return }
                self.rows.append(contentsOf: items.map { AudioItem(id: $0.url, report: $0.report, error: $0.error) })
                self.progress("\(completed) of \(count)")
            }
            var message = Task.isCancelled ? "Stopped" : (count == 0 ? "No new WAV files" : "Scan complete")
            if skipped > 0 { message += " · \(skipped) inaccessible locations" }
            await self?.finish(message)
        }
    }
    private func progress(_ text: String) { status = text }
    private func finish(_ text: String) { status = text; job = nil }
}

struct StereoAnalyzerView: View {
    @State private var batch = AudioBatch()
    @State private var selection: URL?
    @State private var targeted = false
    @State private var filter = "All"
    @State private var query = ""
    private var busy: Bool { batch.job != nil }
    private var visible: [AudioItem] {
        batch.rows.filter { item in
            let match = switch filter {
            case "Mono Candidates": item.suggestion == "Left" || item.suggestion == "Louder"
            case "Review": item.suggestion == "Review"
            case "Errors": item.error != nil
            default: true
            }
            return match && (query.isEmpty || item.id.path.localizedCaseInsensitiveContains(query))
        }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.wav, .folder] + ["bwf", "wave"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Analyze"
        if panel.runModal() == .OK { batch.start(panel.urls) }
    }
    private var controls: some View {
        HStack {
            Button("Add Audio…", systemImage: "plus", action: choose).disabled(busy)
            if busy {
                ProgressView().controlSize(.small)
                Button("Stop") { batch.job?.cancel() }
            } else {
                Button("Clear All", systemImage: "trash") {
                    selection = nil
                    batch = AudioBatch()
                    filter = "All"
                    query = ""
                }.disabled(batch.rows.isEmpty)
            }
            Spacer()
            Picker("Show", selection: $filter) {
                ForEach(["All", "Mono Candidates", "Review", "Errors"], id: \.self) { Text($0) }
            }.labelsHidden().frame(width: 158)
            TextField("Search name or path", text: $query).frame(width: 185)
        }.padding(12)
    }
    private func action(_ item: AudioItem) -> some View {
        Picker("Planned action", selection: Binding(get: { batch.choices[item.id] ?? item.suggestion }, set: { batch.choices[item.id] = $0 })) {
            ForEach(["Review", "Keep", "Left", "Right", "Louder", "(L + R) / 2"], id: \.self) { Text($0) }
        }.labelsHidden().disabled(busy || item.report?.metadata.channels != 2)
    }
    private var results: some View {
        Table(visible, selection: $selection) {
            TableColumn("File Name") { item in
                Text(item.name).lineLimit(1).truncationMode(.middle).help(item.id.path)
            }.width(min: 140, ideal: 235)
            TableColumn("Format") { Text($0.format) }.width(114)
            TableColumn("Analysis") { item in
                HStack(spacing: 5) {
                    if item.suggestion == "Review" { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text(item.analysis)
                }.help(item.detail)
            }.width(125)
            TableColumn("Δ Level (R − L)") { item in
                Text(item.report?.levelDifferenceDB.map { String(format: "%+.3f dB", $0) } ?? "—").monospacedDigit()
            }.width(110)
            TableColumn("Planned Action") { action($0) }.width(128)
        }
        .overlay {
            if batch.rows.isEmpty && !busy {
                ContentUnavailableView("Drop WAV files or folders here", systemImage: "waveform", description: Text("Subfolders are included. Original files stay unchanged."))
            } else if visible.isEmpty && !busy {
                ContentUnavailableView("No matching files", systemImage: "magnifyingglass")
            }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            results
            Divider()
            if let item = visible.first(where: { $0.id == selection }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.id.path).lineLimit(1).truncationMode(.middle).help(item.id.path)
                    Text(item.detail).foregroundStyle(.secondary).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                Divider()
            }
            HStack {
                Text("\(visible.count) of \(batch.rows.count) files").monospacedDigit()
                Text(batch.status).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Export All…", systemImage: "square.and.arrow.up") { batch.export() }
                    .disabled(busy || batch.rows.isEmpty).buttonStyle(.borderedProminent)
            }.font(.callout).padding(10)
        }
        .frame(minWidth: 740, minHeight: 420)
        .overlay { if targeted && !busy { RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy, urls.contains(where: \.isFileURL) else { return false }
            batch.start(urls.filter(\.isFileURL))
            return true
        } isTargeted: { targeted = $0 }
        .alert("Export failed", isPresented: Binding(get: { batch.failure != nil }, set: { if !$0 { batch.failure = nil } })) {
            Button("OK") { batch.failure = nil }
        } message: { Text(batch.failure ?? "") }
        .navigationTitle("Stereo Analyzer")
    }
}
