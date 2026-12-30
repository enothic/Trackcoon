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
    public static func export(_ clips: [AudioMap.Clip], starts: [UUID: Double],
                              mono: [UUID: Int], to destination: URL,
                              progress: @Sendable (String) async -> Void) async throws {
        let fm = FileManager.default
        guard !clips.isEmpty, !fm.fileExists(atPath: destination.path) else { throw Failure("Choose a new output folder. Existing folders are never replaced.") }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".Trackcoon-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: stage) } }
        let lanes = Dictionary(grouping: clips, by: \.key)
        for (index, key) in lanes.keys.sorted().enumerated() {
            try Task.checkCancellation()
            guard let lane = lanes[key], let first = lane.first else { continue }
            let name = first.lane.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.contains("\0") else { throw Failure("Invalid output track name: " + name) }
            await progress("\(index + 1)/\(lanes.count) · \(name)")
            let target = stage.appendingPathComponent(name + ".wav")
            let m = first.metadata
            let channels = mono[first.id] == nil ? m.channels : 1
            let width = m.bitDepth / 8, stride = channels * (m.bitDepth / 8)
            var pieces = [(UInt64, AudioMap.Clip)]()
            for clip in lane {
                let a = clip.metadata
                guard let id = clip.target, let start = starts[id], let frame = UInt64(exactly: (start * Double(m.sampleRate)).rounded()) else { throw Failure("Assign every file to a song first.") }
                if let side = mono[clip.id], a.channels != 2 || !(0...1).contains(side) { throw Failure("Invalid channel for " + name) }
                guard a.sampleRate == m.sampleRate, a.encoding == m.encoding, a.bitDepth == m.bitDepth,
                      (mono[clip.id] == nil ? a.channels : 1) == channels else {
                    throw Failure(name + " has different sample rates, bit depths or channel counts. Split the track or match formats before export.")
                }
                pieces.append((frame, clip))
            }
            pieces.sort { $0.0 < $1.0 }
            var end: UInt64 = 0
            for (start, clip) in pieces {
                guard start >= end else { throw Failure(name + " overlaps. Check duplicate assignments and start times.") }
                guard start <= UInt64(UInt32.max), start + clip.metadata.frames <= (UInt64(UInt32.max) - 128) / UInt64(stride) else { throw Failure(name + " exceeds the RIFF WAV size limit.") }
                end = start + clip.metadata.frames
            }
            let bytes = Int(end) * stride
            func le(_ n: Int, _ size: Int = 4) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
            let floating = m.encoding == .float
            var fmt = le(floating ? 3 : 1, 2) + le(channels, 2) + le(m.sampleRate)
            fmt += le(m.sampleRate * stride) + le(stride, 2) + le(m.bitDepth, 2)
            if floating { fmt += le(0, 2) }
            var body = Data("WAVEfmt ".utf8) + le(fmt.count) + fmt
            if floating { body += Data("fact".utf8) + le(4) + le(Int(end)) }
            body += Data("data".utf8) + le(bytes)
            let header = Data("RIFF".utf8) + le(body.count + bytes + bytes % 2) + body
            try header.write(to: target, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: target)
            do {
                for (start, clip) in pieces {
                    let reader = try WAVReader(url: clip.url)
                    guard reader.metadata == clip.metadata else { throw Failure("Source changed. Reimport " + clip.url.lastPathComponent) }
                    // Seeking past EOF yields zero-filled leading and internal gaps.
                    try output.seek(toOffset: UInt64(header.count) + start * UInt64(stride))
                    try reader.readBlocks { _, data in
                        if let side = mono[clip.id] {
                            var block = Data(count: data.count / 2)
                            block.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                                data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                                    for i in Swift.stride(from: 0, to: dst.count, by: width) {
                                        for j in 0..<width { dst[i+j] = src[i*2 + side*width + j] }
                                    }
                                }
                            }
                            try output.write(contentsOf: block)
                        } else { try output.write(contentsOf: data) }
                    }
                }
                try output.truncate(atOffset: UInt64(header.count + bytes + bytes % 2))
                try output.close()
            } catch { try? output.close(); throw error }
            let check = try WAVReader(url: target).metadata
            guard check.frames == end, check.channels == channels, check.sampleRate == m.sampleRate,
                  check.bitDepth == m.bitDepth, check.encoding == m.encoding else { throw Failure("Verification failed for " + name) }
        }
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: destination)
        complete = true
    }
}
