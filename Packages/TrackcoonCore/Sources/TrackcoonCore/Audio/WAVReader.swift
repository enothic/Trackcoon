import Foundation

public struct WAVMetadata: Sendable, Equatable {
    public enum Encoding: Sendable { case pcm, float }
    public let encoding: Encoding
    public let sampleRate: Int
    public let channels: Int
    public let bitDepth: Int
    public let frames: UInt64
    /// BWF sample frames since midnight. Zero is distinct from a missing bext chunk.
    public let timeReference: UInt64?
    public var duration: Double { Double(frames) / Double(sampleRate) }
    public var bytesPerFrame: Int { channels * (bitDepth / 8) }
    package let start: UInt64
    public var isAIFF: Bool = false
}

public enum WAVError: Error, Equatable {
    case unsupportedFormat, invalidHeader, truncated, incompleteFrame, nonFiniteSample, invalidBlockSize
}

private extension Data {
    func integer<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

private extension FileHandle {
    func exactly(_ count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let part = try read(upToCount: count - result.count), !part.isEmpty else { throw WAVError.truncated }
            if result.isEmpty && part.count == count { return part }
            result.append(part)
        }
        return result
    }
}

/// Read-only, bounded-memory RIFF/WAVE reader. Each pass has an independent file position.
/// Reads audio metadata and sample blocks from RIFF, RF64 and AIFF containers.
public struct WAVReader: Sendable {
    public let url: URL
    public let metadata: WAVMetadata

    public init(url: URL) throws {
        self.url = url
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        let size = try stream.seekToEnd()
        try stream.seek(toOffset: 0)
        let header = try stream.exactly(12)
        if header.prefix(4) == Data("FORM".utf8) {
            metadata = try Self.aiff(stream, header, size)
            return
        }
        let rf64 = header.prefix(4) == Data("RF64".utf8)
        guard rf64 || header.prefix(4) == Data("RIFF".utf8), header.suffix(4) == Data("WAVE".utf8) else {
            throw WAVError.unsupportedFormat
        }

        var limit = UInt64(header.integer(4, UInt32.self)) + 8
        var largeData: UInt64?
        if rf64 {
            let ds = try stream.exactly(36)
            guard ds.prefix(4) == Data("ds64".utf8), ds.integer(4, UInt32.self) >= 28,
                ds.integer(8, UInt64.self) <= size - 8
            else { throw WAVError.invalidHeader }
            limit = ds.integer(8, UInt64.self) + 8
            largeData = ds.integer(16, UInt64.self)
        }
        guard limit <= size else { throw WAVError.truncated }
        var offset: UInt64 = 12
        var format: Data?
        var payload: (start: UInt64, length: UInt64)?
        var reference: UInt64?
        while offset < limit {
            try Task.checkCancellation()
            guard limit - offset >= 8 else { throw WAVError.invalidHeader }
            try stream.seek(toOffset: offset)
            let chunk = try stream.exactly(8)
            var length = UInt64(chunk.integer(4, UInt32.self))
            if let largeData, chunk.prefix(4) == Data("data".utf8), length == UInt32.max { length = largeData }
            offset += 8
            guard length <= limit - offset else { throw WAVError.truncated }
            switch String(decoding: chunk.prefix(4), as: UTF8.self) {
            case "fmt ":
                guard format == nil, length >= 16 else { throw WAVError.invalidHeader }
                format = try stream.exactly(Int(min(length, 40)))
            case "data":
                guard payload == nil else { throw WAVError.unsupportedFormat }
                payload = (offset, length)
            case "bext":
                guard length >= 346 else { throw WAVError.invalidHeader }
                reference = try stream.exactly(346).integer(338, UInt64.self)
            default: break
            }
            offset += length
            if offset < limit { offset += length & 1 }
        }
        guard let fmt = format, let audio = payload else { throw WAVError.invalidHeader }
        var tag = fmt.integer(0, UInt16.self)
        let channels = Int(fmt.integer(2, UInt16.self))
        let rate = Int(fmt.integer(4, UInt32.self))
        let bits = Int(fmt.integer(14, UInt16.self))
        if tag == 0xFFFE {
            guard fmt.count >= 40, fmt.integer(16, UInt16.self) >= 22,
                Int(fmt.integer(18, UInt16.self)) == bits,
                fmt.suffix(14).elementsEqual([0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113])
            else {
                throw WAVError.unsupportedFormat
            }
            tag = fmt.integer(24, UInt16.self)
        }
        guard (1...2).contains(channels), (tag == 1 && [16, 24, 32].contains(bits)) || (tag == 3 && bits == 32) else {
            throw WAVError.unsupportedFormat
        }
        let stride = channels * (bits / 8)
        guard rate > 0, Int(fmt.integer(12, UInt16.self)) == stride,
            Int(fmt.integer(8, UInt32.self)) == rate * stride
        else { throw WAVError.invalidHeader }
        guard audio.length % UInt64(stride) == 0 else { throw WAVError.incompleteFrame }
        metadata = WAVMetadata(
            encoding: tag == 3 ? .float : .pcm, sampleRate: rate, channels: channels,
            bitDepth: bits, frames: audio.length / UInt64(stride), timeReference: reference,
            start: audio.start)
    }

    private static func aiff(_ file: FileHandle, _ header: Data, _ size: UInt64) throws -> WAVMetadata {
        guard header.suffix(4) == Data("AIFF".utf8) else { throw WAVError.unsupportedFormat }
        let end = UInt64(header.integer(4, UInt32.self).byteSwapped) + 8
        guard end <= size else { throw WAVError.truncated }
        var pos: UInt64 = 12, start: UInt64?, bytes: UInt64 = 0
        var common: Data?
        while pos < end {
            try Task.checkCancellation()
            guard end - pos >= 8 else { throw WAVError.invalidHeader }
            try file.seek(toOffset: pos)
            let h = try file.exactly(8)
            let n = UInt64(h.integer(4, UInt32.self).byteSwapped)
            pos += 8
            guard n <= end - pos else { throw WAVError.truncated }
            switch String(decoding: h.prefix(4), as: UTF8.self) {
            case "COMM":
                guard common == nil, n >= 18 else { throw WAVError.invalidHeader }
                common = try file.exactly(18)
            case "SSND":
                guard start == nil, n >= 8 else { throw WAVError.invalidHeader }
                let skip = UInt64(try file.exactly(8).integer(0, UInt32.self).byteSwapped)
                guard skip <= n - 8 else { throw WAVError.truncated }
                start = pos + 8 + skip
                bytes = n - 8 - skip
            default: break
            }
            pos += n + n % 2
        }
        guard let c = common, let start else { throw WAVError.invalidHeader }
        let channels = Int(c.integer(0, UInt16.self).byteSwapped)
        let frames = UInt64(c.integer(2, UInt32.self).byteSwapped)
        let bits = Int(c.integer(6, UInt16.self).byteSwapped)
        let exponent = Int(c.integer(8, UInt16.self).byteSwapped) - 16383
        let frequency = Double(c.integer(10, UInt64.self).byteSwapped) * pow(2, Double(exponent - 63))
        guard let rate = Int(exactly: frequency), (1...768000).contains(rate),
            (1...2).contains(channels), [16, 24, 32].contains(bits)
        else { throw WAVError.unsupportedFormat }
        guard bytes >= frames * UInt64(channels * bits / 8) else { throw WAVError.truncated }
        return WAVMetadata(
            encoding: .pcm, sampleRate: rate, channels: channels, bitDepth: bits,
            frames: frames, timeReference: nil, start: start, isAIFF: true)
    }

    package func block(_ stream: FileHandle, count: Int) throws -> Data {
        var data = try stream.exactly(count * metadata.bytesPerFrame)
        if metadata.isAIFF { data.swapSamples(width: metadata.bitDepth / 8) }
        return data
    }

    /// Original interleaved little-endian frames, including all source silence.
    public func readBlocks(framesPerBlock: Int = 16384, _ body: (UInt64, Data) throws -> Void) throws {
        guard (1...1048576).contains(framesPerBlock) else { throw WAVError.invalidBlockSize }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        try stream.seek(toOffset: metadata.start)
        var frame: UInt64 = 0
        while frame < metadata.frames {
            try Task.checkCancellation()
            let count = min(UInt64(framesPerBlock), metadata.frames - frame)
            try body(frame, block(stream, count: Int(count)))
            frame += count
        }
    }

    /// Decode to Double only for measurement. Integer PCM up to 32 bits is represented exactly.
    @inline(__always)
    package func scan(_ body: (Double, Double) -> Void) throws {
        let width = metadata.bitDepth / 8
        let step = metadata.bytesPerFrame
        let floating = metadata.encoding == .float
        try readBlocks(framesPerBlock: 131072) { _, data in
            try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                // The block contains only complete frames. Specialize packed 24-bit
                // stereo here to avoid branching on channel layout per sample.
                if width == 3 && step == 6 {
                    var i = 0
                    while i < bytes.count {
                        let l =
                            Int32(bytes[i]) | (Int32(bytes[i + 1]) << 8) | (Int32(Int8(bitPattern: bytes[i + 2])) << 16)
                        let r =
                            Int32(bytes[i + 3]) | (Int32(bytes[i + 4]) << 8)
                            | (Int32(Int8(bitPattern: bytes[i + 5])) << 16)
                        body(Double(l) / 8388608, Double(r) / 8388608)
                        i += 6
                    }
                    return
                }

                func sample(_ i: Int) -> Double {
                    if floating {
                        return Double(
                            Float(
                                bitPattern: UInt32(
                                    littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))))
                    }
                    if width == 2 {
                        return Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                            / 32768
                    }
                    if width == 3 {
                        let v =
                            Int32(bytes[i]) | (Int32(bytes[i + 1]) << 8) | (Int32(Int8(bitPattern: bytes[i + 2])) << 16)
                        return Double(v) / 8388608
                    }
                    return Double(Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int32.self)))
                        / 2147483648
                }
                for i in stride(from: 0, to: bytes.count, by: step) {
                    let l = sample(i)
                    let r = step == width ? 0 : sample(i + width)
                    guard l.isFinite && r.isFinite else { throw WAVError.nonFiniteSample }
                    body(l, r)
                }
            }
        }
    }
}

public extension WAVReader {
    enum MonoChannel: Sendable { case left, right, average }

    /// Write a new mono file. Preserve BWF bext, omitting stereo-specific metadata.
    func exportMono(to destination: URL, channel: MonoChannel) throws {
        let m = metadata
        guard m.channels == 2 else { throw WAVError.unsupportedFormat }
        let width = m.bitDepth / 8
        let length = Int(m.frames) * width
        guard length < Int(UInt32.max) - 128 else { throw WAVError.unsupportedFormat }
        let floating = m.encoding == .float
        func le(_ value: Int, _ count: Int = 4) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }

        var fmt = le(floating ? 3 : 1, 2) + le(1, 2) + le(m.sampleRate)
        fmt += le(m.sampleRate * width) + le(width, 2) + le(m.bitDepth, 2)
        if floating { fmt += le(0, 2) }
        var header = Data("WAVEfmt ".utf8) + le(fmt.count) + fmt
        if floating { header += Data("fact".utf8) + le(4) + le(Int(m.frames)) }
        if m.timeReference != nil {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var pos: UInt64 = 12
            while true {
                try input.seek(toOffset: pos)
                let chunk = try input.exactly(8)
                let size = Int(chunk.integer(4, UInt32.self))
                if chunk.prefix(4) == Data("bext".utf8) {
                    guard size <= 16_777_216 else { throw WAVError.unsupportedFormat }
                    header += chunk
                    header += try input.exactly(size)
                    if size % 2 != 0 { header.append(0) }
                    break
                }
                pos += UInt64(8 + size + size % 2)
            }
        }
        guard length + header.count + 16 <= Int(UInt32.max) else { throw WAVError.unsupportedFormat }
        header += Data("data".utf8) + le(length)
        header = Data("RIFF".utf8) + le(header.count + length + length % 2) + header
        try header.write(to: destination, options: .withoutOverwriting)
        var verified = false
        defer { if !verified { try? FileManager.default.removeItem(at: destination) } }
        let output = try FileHandle(forWritingTo: destination)
        try output.seekToEnd()
        try readBlocks { _, data in
            var mono = Data(count: data.count / 2)
            try mono.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                try data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    func signed(_ i: Int) -> Int64 {
                        var value = Int64(Int8(bitPattern: src[i + width - 1]))
                        for j in (0..<(width - 1)).reversed() { value = (value << 8) | Int64(src[i + j]) }
                        return value
                    }
                    for i in stride(from: 0, to: dst.count, by: width) {
                        let offset = i * 2
                        if channel != .average {
                            let start = offset + (channel == .right ? width : 0)
                            for j in 0..<width { dst[i + j] = src[start + j] }
                        } else if floating {
                            let l = src.loadUnaligned(fromByteOffset: offset, as: Float.self)
                            let r = src.loadUnaligned(fromByteOffset: offset + 4, as: Float.self)
                            let result = Float((Double(l) + Double(r)) / 2)
                            guard result.isFinite else { throw WAVError.nonFiniteSample }
                            dst.storeBytes(of: result, toByteOffset: i, as: Float.self)
                        } else {
                            let sum = signed(offset) + signed(offset + width)
                            let mean = Int64((Double(sum) / 2).rounded(.toNearestOrEven))
                            for j in 0..<width { dst[i + j] = UInt8(truncatingIfNeeded: mean >> (8 * j)) }
                        }
                    }
                }
            }
            try output.write(contentsOf: mono)
        }
        if length % 2 != 0 { try output.write(contentsOf: Data([0])) }
        try output.close()
        let check = try WAVReader(url: destination).metadata
        guard check.channels == 1, check.frames == m.frames, check.bitDepth == m.bitDepth,
            check.encoding == m.encoding, check.sampleRate == m.sampleRate,
            check.timeReference == m.timeReference
        else { throw WAVError.invalidHeader }
        verified = true
    }
}

package extension Data {
    mutating func swapSamples(width: Int) {
        withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
            for i in stride(from: 0, to: b.count, by: width) {
                b.swapAt(i, i + width - 1)
                if width == 4 { b.swapAt(i + 1, i + 2) }
            }
        }
    }
}
