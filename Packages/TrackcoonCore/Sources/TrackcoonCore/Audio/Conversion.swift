import Foundation
import AVFAudio

public enum AudioDepth: String, Sendable, CaseIterable {
    case pcm16 = "16 bit", pcm24 = "24 bit", pcm32 = "32 bit", float = "32 Float"
    public var bits: Int { self == .pcm16 ? 16 : self == .pcm24 ? 24 : 32 }
    public init(_ metadata: WAVMetadata) {
        self =
            metadata.encoding == .float
            ? .float : metadata.bitDepth == 16 ? .pcm16 : metadata.bitDepth == 24 ? .pcm24 : .pcm32
    }
}

public struct AudioFormat: Sendable, Equatable {
    public let rate: Int
    public let depth: AudioDepth
    public let aiff: Bool
    public init(rate: Int, depth: AudioDepth, aiff: Bool = false) {
        self.rate = rate
        self.depth = depth
        self.aiff = aiff
    }

    public init(_ m: WAVMetadata) { self.init(rate: m.sampleRate, depth: AudioDepth(m), aiff: m.isAIFF) }
    public var label: String { "\(rate) Hz · \(depth.rawValue) · " + (aiff ? "AIFF" : "WAV") }
    public var ext: String { aiff ? "aiff" : "wav" }
}

/// Resolve batch defaults once, then apply any per-source overrides for standalone conversion.
public struct ConversionOptions: Sendable {
    public enum Rate: String, Sendable, CaseIterable {
        case lowest = "Lowest", highest = "Highest", original = "Original", fixed = "Custom"
    }

    public enum Depth: String, Sendable, CaseIterable {
        case highest = "Highest", lowest = "Lowest", original = "Original", fixed = "Custom"
    }

    public enum Dither: String, Sendable, CaseIterable { case automatic = "Automatic", off = "Off", tpdf = "TPDF" }
    public enum Quality: String, Sendable, CaseIterable { case high = "High", maximum = "Maximum" }
    public var rate: Rate = .lowest
    public var depth: Depth = .highest
    public var fixedRate = 44100
    public var fixedDepth = AudioDepth.pcm24
    public var aiff = false
    public var quality: Quality = .maximum
    public var dither: Dither = .automatic
    public var gainDB = 0.0
    public init() {}
    public func resolve(_ files: [WAVMetadata], original: WAVMetadata? = nil) -> AudioFormat? {
        guard let first = original ?? files.first else { return nil }
        var hz = rate == .fixed ? fixedRate : first.sampleRate
        var bits = depth == .fixed ? fixedDepth : AudioDepth(first)
        for file in files {
            if rate == .lowest { hz = min(hz, file.sampleRate) }
            if rate == .highest { hz = max(hz, file.sampleRate) }
            let candidate = AudioDepth(file)
            if (depth == .lowest && candidate.rank < bits.rank) || (depth == .highest && candidate.rank > bits.rank) {
                bits = candidate
            }
        }
        return AudioFormat(rate: hz, depth: bits, aiff: aiff)
    }

    public func needsDither(_ m: WAVMetadata, _ out: AudioFormat) -> Bool {
        guard out.depth != .float, dither != .off else { return false }
        return dither == .tpdf || gainDB != 0 || m.sampleRate != out.rate || m.encoding == .float
            || m.bitDepth > out.depth.bits
    }

    /// Matching headers alone do not permit copying when gain or dither changes the samples.
    public func passthrough(_ m: WAVMetadata, _ out: AudioFormat) -> Bool {
        AudioFormat(m) == out && !needsDither(m, out) && gainDB == 0
    }
}

private extension AudioDepth {
    var rank: Int { self == .float ? 33 : bits }
}

public enum ConversionError: LocalizedError {
    case invalidFormat, tooLarge, resampling, clipping(String)
    public var errorDescription: String? {
        switch self {
        case .invalidFormat: "Invalid output format. AIFF requires integer PCM."
        case .tooLarge: "This file exceeds the AIFF size limit. Select WAV for automatic RF64."
        case .resampling: "Audio conversion failed to produce the required number of frames."
        case .clipping(let name):
            "\(name) exceeds the integer output range. Select WAV 32 Float or lower the common gain and retry. No files were exported."
        }
    }
}

package extension AudioFormat {
    func header(frames: UInt64, channels: Int) throws -> Data {
        guard (1...768000).contains(rate), (1...2).contains(channels), !(aiff && depth == .float),
            frames < UInt64(Int64.max / 16)
        else { throw ConversionError.invalidFormat }
        let stride = channels * depth.bits / 8
        let bytes = frames * UInt64(stride)
        let padded = bytes + bytes % 2
        func field(_ n: UInt64, _ count: Int = 4) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: n >> (8 * (aiff ? count - 1 - $0 : $0))) })
        }

        func word(_ n: Int) -> Data { field(UInt64(n), 2) }
        if aiff {
            guard padded + 46 <= UInt32.max else { throw ConversionError.tooLarge }
            let e = 63 - UInt64(rate).leadingZeroBitCount
            let hz = word(16383 + e) + field(UInt64(rate) << (63 - e), 8)
            var h = Data("FORM".utf8) + field(padded + 46) + Data("AIFFCOMM".utf8) + field(18)
            h += word(channels) + field(frames) + word(depth.bits) + hz
            return h + Data("SSND".utf8) + field(bytes + 8) + field(0, 8)
        }
        let floating = depth == .float
        var fmt = word(floating ? 3 : 1) + word(channels) + field(UInt64(rate))
        fmt += field(UInt64(rate * stride)) + word(stride) + word(depth.bits)
        if floating { fmt += word(0) }
        var body = Data("fmt ".utf8) + field(UInt64(fmt.count)) + fmt
        let max32 = UInt64(UInt32.max)
        if floating { body += Data("fact".utf8) + field(4) + field(min(max32, frames)) }
        let size = UInt64(body.count) + padded + 12
        body += Data("data".utf8) + field(size > max32 ? max32 : bytes)
        if size <= max32 { return Data("RIFF".utf8) + field(size) + Data("WAVE".utf8) + body }
        var h = Data("RF64".utf8) + field(max32) + Data("WAVEds64".utf8) + field(28)
        h += field(size + 36, 8) + field(bytes, 8) + field(frames, 8) + field(0)
        return h + body
    }
}

// MARK: - Sample conversion

package protocol DitherProcessor { mutating func noise() -> Double }
private struct TPDF: DitherProcessor {
    var state = UInt64.random(in: 1...UInt64.max)
    mutating func uniform() -> Double {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return Double((state &* 2685821657736338717) >> 11) * 0x1p-53
    }
    mutating func noise() -> Double { uniform() - uniform() }
}

private func decode(_ b: UnsafeRawBufferPointer, _ i: Int, _ m: WAVMetadata) -> Double {
    if m.encoding == .float { return Double(b.loadUnaligned(fromByteOffset: i, as: Float.self)) }
    switch m.bitDepth {
    case 16: return Double(b.loadUnaligned(fromByteOffset: i, as: Int16.self)) / 32768
    case 24:
        let v = Int32(b[i]) | (Int32(b[i + 1]) << 8) | (Int32(Int8(bitPattern: b[i + 2])) << 16)
        return Double(v) / 8388608
    default: return Double(b.loadUnaligned(fromByteOffset: i, as: Int32.self)) / 2147483648
    }
}

// One synchronous converter owns this pull callback for the entire clip.
private final class Feed: @unchecked Sendable {
    let reader: WAVReader
    let format: AVAudioFormat
    let file: FileHandle
    let side: Int?
    var cursor: UInt64 = 0
    var failure: Error?
    init(_ reader: WAVReader, _ format: AVAudioFormat, _ side: Int?) throws {
        self.reader = reader
        self.format = format
        self.side = side
        file = try FileHandle(forReadingFrom: reader.url)
        try file.seek(toOffset: reader.metadata.start)
    }
    deinit { try? file.close() }
    func pull(_ requested: UInt32, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        let m = reader.metadata
        do {
            try Task.checkCancellation()
            let capacity = min(requested, 32768)
            guard capacity > 0, cursor < m.frames + 524288,
                let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
                let data = block.floatChannelData
            else { throw ConversionError.resampling }
            block.frameLength = capacity
            let count = Int(min(UInt64(capacity), m.frames - min(m.frames, cursor)))
            let bytes = try reader.block(file, count: count)
            try bytes.withUnsafeBytes { b in
                for c in 0..<Int(format.channelCount) {
                    let samples = data[c]
                    for i in 0..<count {
                        let value = Float(decode(b, i * m.bytesPerFrame + (side ?? c) * (m.bitDepth / 8), m))
                        guard value.isFinite else { throw WAVError.nonFiniteSample }
                        samples[i] = value
                    }

                    // Zero extension supplies filter look-ahead. The caller limits the output duration.
                    for i in count..<Int(capacity) { samples[i] = 0 }
                }
            }
            cursor += UInt64(capacity)
            status.pointee = .haveData
            return block
        } catch {
            failure = error
            status.pointee = .endOfStream
            return nil
        }
    }
}

package protocol SampleRateConverter {
    func run(frames: UInt64, receive: (AVAudioPCMBuffer) throws -> Void) throws
}

private struct AppleSRC: SampleRateConverter {
    let reader: WAVReader
    let rate: Int
    let side: Int?
    let quality: ConversionOptions.Quality
    func run(frames: UInt64, receive: (AVAudioPCMBuffer) throws -> Void) throws {
        let m = reader.metadata
        let channels = AVAudioChannelCount(side == nil ? m.channels : 1)
        guard (8000...384000).contains(m.sampleRate), (8000...384000).contains(rate),
            let src = AVAudioFormat(standardFormatWithSampleRate: Double(m.sampleRate), channels: channels),
            let dst = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels),
            let converter = AVAudioConverter(from: src, to: dst),
            let buffer = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: 8192)
        else { throw ConversionError.invalidFormat }
        converter.sampleRateConverterQuality = (quality == .maximum ? AVAudioQuality.max : .high).rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter.primeMethod = .normal
        let feed = try Feed(reader, src, side)
        var remaining = frames
        while remaining > 0 {
            try Task.checkCancellation()
            var error: NSError?
            buffer.frameLength = 0
            let status = converter.convert(to: buffer, error: &error) { feed.pull($0, $1) }
            if let failure = feed.failure { throw failure }
            if let error { throw error }
            guard status != .error, buffer.frameLength > 0 else { throw ConversionError.resampling }
            buffer.frameLength = min(buffer.frameLength, UInt32(clamping: remaining))
            try receive(buffer)
            remaining -= UInt64(buffer.frameLength)
        }
    }
}

package extension WAVReader {
    func writeAudio(to file: FileHandle, frames: UInt64, side: Int?, format: AudioFormat, options: ConversionOptions)
        throws
    {
        let m = metadata
        let channels = side == nil ? m.channels : 1
        let width = format.depth.bits / 8
        let gain = pow(10, options.gainDB / 20)
        let dither = options.needsDither(m, format)
        var rng = TPDF()
        let scale = Double(1 << (format.depth.bits - 1))
        func encode(_ count: Int, sample: (Int, Int) -> Double) throws {
            var bytes = Data(count: count * channels * width)
            try bytes.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
                var offset = 0
                for i in 0..<count {
                    for c in 0..<channels {
                        let x = sample(i, c) * gain
                        guard x.isFinite else { throw WAVError.nonFiniteSample }
                        if format.depth == .float {
                            guard Float(x).isFinite else { throw WAVError.nonFiniteSample }
                            b.storeBytes(of: Float(x), toByteOffset: offset, as: Float.self)
                        } else {
                            guard abs(x) <= 1 else { throw ConversionError.clipping(url.lastPathComponent) }
                            let rounded = (x * scale + (dither ? rng.noise() : 0)).rounded(.toNearestOrEven)
                            let v = Int(max(-scale, min(scale - 1, rounded)))
                            for j in 0..<width { b[offset + j] = UInt8(truncatingIfNeeded: v >> (j * 8)) }
                        }
                        offset += width
                    }
                }
            }
            if format.aiff { bytes.swapSamples(width: width) }
            try file.write(contentsOf: bytes)
        }
        if format.rate != m.sampleRate {
            try AppleSRC(reader: self, rate: format.rate, side: side, quality: options.quality).run(frames: frames) {
                block in
                guard let values = block.floatChannelData else { throw ConversionError.resampling }
                try encode(Int(block.frameLength)) { i, c in Double(values[c][i]) }
            }
        } else {
            guard frames == m.frames else { throw ConversionError.resampling }
            try readBlocks { _, data in
                if AudioDepth(m) == format.depth && !dither && side == nil && gain == 1 {
                    var bytes = data
                    if format.aiff { bytes.swapSamples(width: width) }
                    try file.write(contentsOf: bytes)
                } else {
                    try data.withUnsafeBytes { b in
                        try encode(data.count / m.bytesPerFrame) { i, c in
                            decode(b, i * m.bytesPerFrame + (side ?? c) * (m.bitDepth / 8), m)
                        }
                    }
                }
            }
        }
    }
}
