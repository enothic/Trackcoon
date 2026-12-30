import Foundation

/// Audio-only positions use the longest source, including its recorded silence.
public enum AudioRender {
    public struct Failure: LocalizedError {
        let reason: String
        public var errorDescription: String? { reason }
        init(_ text: String) { reason = text }
    }

    public static func starts(order: [UUID], clips: [AudioMap.Clip], gap: Double) -> [UUID: Double] {
        var time = 0.0, result = [UUID: Double]()
        for id in order {
            result[id] = time
            time += (clips.filter { $0.target == id }.map { $0.metadata.duration }.max() ?? 0) + max(0, gap)
        }
        return result
    }

    public static func channel(_ report: StereoReport?) -> Int? {
        switch report?.kind {
        case .dualMono, .ditheredMono: return 0
        case .pannedMono: return (report?.levelDifferenceDB ?? 0) > 0 ? 1 : 0
        default: return nil
        }
    }

    private struct Job: Sendable {
        let path: String
        let clips: [AudioMap.Clip]
        let format: AudioFormat
        let copy: Bool
    }

    /// Render one file per output lane. The start map uses song IDs and seconds from the session origin.
    public static func export(
        _ clips: [AudioMap.Clip], starts: [UUID: Double],
        mono: [UUID: Int], to destination: URL, options: ConversionOptions = .init(),
        progress: @Sendable (String) async -> Void
    ) async throws {
        guard let format = options.resolve(clips.map(\.metadata)),
            options.rate != .original, options.depth != .original
        else { throw Failure("Choose one session format.") }
        let lanes = Dictionary(grouping: clips, by: \.key)
        var jobs = [Job]()
        for key in lanes.keys.sorted() {
            guard let lane = lanes[key], let first = lane.first else { continue }
            let name = first.lane.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.contains("\0")
            else { throw Failure("Invalid output track name: " + name) }
            jobs.append(Job(path: name + "." + format.ext, clips: lane, format: format, copy: false))
        }
        try await run(jobs, starts: starts, mono: mono, to: destination, options: options, progress: progress)
    }

    /// Convert each source independently, optionally retaining its path relative to the import root.
    public static func convert(
        _ clips: [AudioMap.Clip], mono: [UUID: Int], to destination: URL,
        options: ConversionOptions, folders: Bool = true, baseFolder: URL? = nil, skipMatching: Bool = false,
        progress: @Sendable (String) async -> Void
    ) async throws {
        let metadata = clips.map(\.metadata)
        guard let base = options.resolve(metadata) else { throw Failure("No input files.") }
        var parent = (baseFolder ?? clips[0].url.deletingLastPathComponent()).pathComponents
        for clip in clips {
            let path = clip.url.deletingLastPathComponent().pathComponents
            while !path.starts(with: parent) { parent.removeLast() }
        }

        var jobs = [Job]()
        for clip in clips {
            let m = clip.metadata
            let format = AudioFormat(
                rate: options.rate == .original ? m.sampleRate : base.rate,
                depth: options.depth == .original ? AudioDepth(m) : base.depth, aiff: options.aiff)
            let copy = options.passthrough(m, format) && mono[clip.id] == nil
            if copy && skipMatching { continue }
            var parts =
                folders ? Array(clip.url.deletingLastPathComponent().pathComponents.dropFirst(parent.count)) : []
            parts.append(
                copy
                    ? clip.url.lastPathComponent : clip.url.deletingPathExtension().lastPathComponent + "." + format.ext
            )
            guard parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." && $0 != "/" }) else {
                throw Failure("Invalid output path.")
            }
            jobs.append(Job(path: parts.joined(separator: "/"), clips: [clip], format: format, copy: copy))
        }
        try await run(jobs, starts: nil, mono: mono, to: destination, options: options, progress: progress)
    }

    private static func run(
        _ jobs: [Job], starts: [UUID: Double]?, mono: [UUID: Int], to destination: URL,
        options: ConversionOptions, progress: @Sendable (String) async -> Void
    ) async throws {
        let fm = FileManager.default
        guard !jobs.isEmpty else { throw Failure("Nothing to convert. All files already match.") }
        guard !fm.fileExists(atPath: destination.path) else {
            throw Failure("Choose a new output folder. Existing folders are never replaced.")
        }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".Trackcoon-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: stage) } }
        // Check for name collisions before parallel workers begin creating files.
        var seen = Set<String>()
        for job in jobs {
            guard seen.insert(job.path.lowercased().precomposedStringWithCanonicalMapping).inserted else {
                throw Failure("Duplicate output: " + job.path + ". Check names or preserve folders.")
            }
            let dir = stage.appendingPathComponent(job.path).deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try await withThrowingTaskGroup(of: String.self) { group in
            var iterator = jobs.makeIterator()
            func enqueue(_ job: Job) {
                group.addTask {
                    try Task.checkCancellation()
                    let target = stage.appendingPathComponent(job.path)
                    try render(job, starts: starts, mono: mono, target: target, options: options)
                    return job.path
                }
            }
            await progress("0/\(jobs.count) · " + jobs[0].path)
            for _ in 0..<min(4, jobs.count) { if let job = iterator.next() { enqueue(job) } }
            var done = 0
            while let path = try await group.next() {
                try Task.checkCancellation()
                done += 1
                await progress("\(done)/\(jobs.count) · " + path)
                if let job = iterator.next() { enqueue(job) }
            }
        }
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: destination)
        complete = true
    }

    private static func render(
        _ job: Job, starts: [UUID: Double]?, mono: [UUID: Int], target: URL,
        options: ConversionOptions
    ) throws {
        let format = job.format
        let first = job.clips[0]
        if job.copy {
            guard try WAVReader(url: first.url).metadata == first.metadata else {
                throw Failure("Source changed: " + job.path)
            }
            try FileManager.default.copyItem(at: first.url, to: target)
            return
        }
        let channels = mono[first.id] == nil ? first.metadata.channels : 1
        let stride = UInt64(channels * format.depth.bits / 8)
        let rate = Double(format.rate)
        var pieces = [(start: UInt64, end: UInt64, clip: AudioMap.Clip)]()
        for clip in job.clips {
            let m = clip.metadata
            // Conversion starts at frame zero. A merge requires a valid timeline position for every clip.
            let time = starts == nil ? 0 : clip.target.flatMap { starts?[$0] }
            guard let seconds = time, seconds >= 0,
                let start = UInt64(exactly: (seconds * rate).rounded()),
                let end = format.rate == m.sampleRate
                    ? UInt64(exactly: Double(start) + Double(m.frames))
                    : UInt64(exactly: ((seconds + m.duration) * rate).rounded()),
                end >= start, end > start || m.frames == 0
            else { throw Failure("Invalid song position or clip shorter than one output frame: " + job.path) }
            if let side = mono[clip.id], m.channels != 2 || !(0...1).contains(side) {
                throw Failure("Invalid channel for " + job.path)
            }
            guard (mono[clip.id] == nil ? m.channels : 1) == channels else {
                throw Failure(job.path + " mixes mono and stereo. Check mono candidates or use separate tracks.")
            }
            pieces.append((start, end, clip))
        }
        pieces.sort { $0.start < $1.start }
        var end: UInt64 = 0
        for piece in pieces {
            guard piece.start >= end else {
                throw Failure(job.path + " overlaps. Check duplicate assignments and start times.")
            }
            end = piece.end
        }
        let header = try format.header(frames: end, channels: channels)
        try header.write(to: target, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: target)
        do {
            for (start, stop, clip) in pieces {
                let reader = try WAVReader(url: clip.url)
                guard reader.metadata == clip.metadata else {
                    throw Failure("Source changed: " + clip.url.lastPathComponent)
                }

                // Seeking over gaps leaves silence without allocating a buffer for the entire timeline.
                try output.seek(toOffset: UInt64(header.count) + start * stride)
                try reader.writeAudio(
                    to: output, frames: stop - start, side: mono[clip.id], format: format, options: options)
                guard try output.offset() == UInt64(header.count) + stop * stride else {
                    throw ConversionError.resampling
                }
            }
            try output.truncate(atOffset: UInt64(header.count) + end * stride + (end * stride) % 2)
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        let check = try WAVReader(url: target).metadata
        guard check.frames == end, check.channels == channels, AudioFormat(check) == format else {
            throw Failure("Verification failed for " + job.path)
        }
    }
}
