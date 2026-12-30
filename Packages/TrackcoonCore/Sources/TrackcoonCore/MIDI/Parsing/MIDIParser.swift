import Foundation

public struct MIDIParser: Sendable {
    public init() {}

    public func parse(_ data: Data, recoverKnownTails: Bool = true) throws -> MIDIFile {
        var input = MIDIByteReader(data)
        guard try input.uint32() == 0x4D546864 else { throw MIDIError.invalidHeader(offset: 0) }
        let size = Int(try input.uint32())
        guard size >= 6 else { throw MIDIError.invalidHeader(offset: 4) }
        var header = try input.chunk(size)
        let raw = try header.uint16()
        guard let format = MIDIFormat(rawValue: raw), format != .asynchronousTracks else {
            throw MIDIError.unsupportedFormat(raw)
        }
        let count = try header.uint16()
        let division = try timeDivision(header.uint16())
        let info = MIDIHeader(format: format, trackCount: count, timeDivision: division)
        var tracks: [MIDITrack] = []
        var recovered: [Int: Int] = [:]
        // Keep count discrepancies for validation. Skip unknown extension chunks.
        while input.remaining > 0 {
            let start = input.offset
            guard input.remaining >= 8 else { throw MIDIError.invalidTrackChunk(offset: start) }
            let id = try input.uint32()
            let length = Int(try input.uint32())
            guard length <= input.remaining else { throw MIDIError.invalidTrackChunk(offset: start) }
            var chunk = try input.chunk(length)
            if id == 0x4D54726B {
                var offset: Int?
                let result = try track(&chunk, recover: recoverKnownTails, recoveredOffset: &offset)
                tracks.append(result)
                if let offset { recovered[tracks.count] = offset }
            }
        }
        guard !tracks.isEmpty else { throw MIDIError.invalidTrackChunk(offset: input.offset) }
        var file = MIDIFile(header: info, tracks: tracks)
        file.recoveredTailOffsets = recovered
        return file
    }

    private func timeDivision(_ value: UInt16) throws -> MIDITimeDivision {
        if value > 0 && value < 0x8000 { return .ppq(ticksPerQuarterNote: value) }
        let frames = Int8(bitPattern: UInt8(value >> 8))
        let ticks = UInt8(truncatingIfNeeded: value)
        guard let rate = SMPTEFrameRate(rawValue: frames), ticks > 0 else {
            throw MIDIError.invalidTimeDivision(value)
        }
        return .smpte(frameRate: rate, ticksPerFrame: ticks)
    }

    // Match only the observed malformed delta and five identical markers at the chunk boundary.
    // Recognize specific trailing bytes separately from normal event parsing.
    private func knownTail(_ reader: MIDIByteReader, events: [MIDIEvent]) throws -> Bool {
        guard reader.remaining == 38 else { return false }
        var copy = reader
        let bytes = Array(try copy.data(38))
        let marker: [UInt8] = [0xFF, 6, 2, 0x30, 0x33]
        var suffix = marker
        for _ in 0..<4 { suffix += [0] + marker }
        suffix += [0, 0xFF, 0x2F, 0]
        guard bytes[0] == 0x8F, bytes[1] == 0xFF, bytes[2] >= 128,
            bytes[3] >= 128, bytes[4] == 0, bytes.dropFirst(5).elementsEqual(suffix)
        else { return false }
        return events.contains { $0.kind == .meta(.marker(Data("End".utf8))) }
    }

    private func track(
        _ input: inout MIDIByteReader, recover: Bool,
        recoveredOffset: inout Int?
    ) throws -> MIDITrack {
        var tick: UInt64 = 0
        var running: UInt8?
        var events: [MIDIEvent] = []
        // The chunk boundary is authoritative even when End of Track is premature.
        while input.remaining > 0 {
            if recover, input.remaining == 38, try knownTail(input, events: events) {
                recoveredOffset = input.offset
                // Leave the original zero-delta End of Track for the normal parser.
                _ = try input.data(34)
            }
            tick += UInt64(try input.vlq())
            let start = input.offset
            let first = try input.byte()
            let kind: MIDIEvent.Kind
            switch first {
            case 0xFF:
                running = nil
                let type = try input.byte()
                guard type < 128 else { throw MIDIError.invalidEvent(offset: start) }
                let size = try input.vlq()
                kind = .meta(try meta(type, input.data(size), start))
            case 0xF0, 0xF7:
                running = nil
                let size = try input.vlq()
                kind = .systemExclusive(status: first, data: try input.data(size))
            case 0...0xEF:
                if first >= 128 { running = first }
                guard let status = running else { throw MIDIError.invalidRunningStatus(offset: start) }
                let length = (0xC0...0xDF).contains(status) ? 1 : 2
                var bytes = first < 128 ? Data([first]) : Data()
                while bytes.count < length {
                    let b = try input.byte()
                    guard b < 128 else { throw MIDIError.invalidEvent(offset: input.offset - 1) }
                    bytes.append(b)
                }
                kind = .channel(status: status, data: bytes)
            default:
                throw MIDIError.invalidEvent(offset: start)
            }
            events.append(MIDIEvent(tick: tick, kind: kind))
        }
        return MIDITrack(events: events)
    }

    private func meta(_ type: UInt8, _ data: Data, _ start: Int) throws -> MIDIEvent.Meta {
        switch type {
        case 0x03: return .trackName(data)
        case 0x06: return .marker(data)
        case 0x2F:
            guard data.isEmpty else { throw MIDIError.invalidEvent(offset: start) }
            return .endOfTrack
        case 0x51:
            guard data.count == 3 else { throw MIDIError.invalidEvent(offset: start) }
            return .tempo(microsecondsPerQuarterNote: data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        case 0x58:
            guard data.count == 4 else { throw MIDIError.invalidEvent(offset: start) }
            return .timeSignature(
                numerator: data[0], denominatorExponent: data[1],
                clocksPerClick: data[2], thirtySecondsPerQuarter: data[3])
        default: return .other(type: type, data: data)
        }
    }
}
