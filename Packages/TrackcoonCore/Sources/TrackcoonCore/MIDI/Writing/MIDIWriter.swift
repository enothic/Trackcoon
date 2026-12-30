import Foundation

/// Standard MIDI File encoder. Emits explicit channel status bytes and preserves text bytes.
public struct MIDIWriter: Sendable {
    public enum Failure: Error, Equatable {
        case invalidHeader, invalidDivision, variableLengthOverflow(UInt64), trackTooLarge
        case invalidEnd(track: Int), unordered(track: Int, tick: UInt64), invalidEvent(tick: UInt64)
        case verificationFailed
    }

    public init() {}

    /// Verify the complete output before replacing an existing destination.
    public func write(_ file: MIDIFile, to url: URL) throws {
        let data = try encode(file)
        let decoded = try MIDIParser().parse(data, recoverKnownTails: false)
        guard decoded.header == file.header, decoded.tracks == file.tracks else {
            throw Failure.verificationFailed
        }
        try data.write(to: url, options: .atomic)
    }

    public func encode(_ file: MIDIFile) throws -> Data {
        let h = file.header
        guard h.format != .asynchronousTracks, !file.tracks.isEmpty,
            Int(h.trackCount) == file.tracks.count,
            h.format != .singleTrack || h.trackCount == 1
        else { throw Failure.invalidHeader }
        let division: UInt16
        switch h.timeDivision {
        case .ppq(let ppq):
            guard (1...32767).contains(ppq) else { throw Failure.invalidDivision }
            division = ppq
        case let .smpte(rate, ticks):
            guard ticks > 0 else { throw Failure.invalidDivision }
            division = UInt16(UInt8(bitPattern: rate.rawValue)) << 8 | UInt16(ticks)
        }

        var output = Data("MThd".utf8)
        output.appendBigEndian(UInt32(6))
        output.appendBigEndian(h.format.rawValue)
        output.appendBigEndian(h.trackCount)
        output.appendBigEndian(division)
        for (index, track) in file.tracks.enumerated() {
            var bytes = Data()
            var previous: UInt64 = 0
            guard track.events.last?.kind == .meta(.endOfTrack) else {
                throw Failure.invalidEnd(track: index + 1)
            }
            for (i, event) in track.events.enumerated() {
                guard event.tick >= previous else { throw Failure.unordered(track: index + 1, tick: event.tick) }
                if event.kind == .meta(.endOfTrack) && i != track.events.count - 1 {
                    throw Failure.invalidEnd(track: index + 1)
                }
                try bytes.appendVLQ(event.tick - previous)
                try append(event, to: &bytes)
                previous = event.tick
                guard bytes.count <= Int(UInt32.max) else { throw Failure.trackTooLarge }
            }
            output.append(contentsOf: "MTrk".utf8)
            output.appendBigEndian(UInt32(bytes.count))
            output.append(bytes)
        }
        return output
    }

    private func append(_ event: MIDIEvent, to data: inout Data) throws {
        let invalid = Failure.invalidEvent(tick: event.tick)
        switch event.kind {
        case let .channel(status, bytes):
            let count = (0xC0...0xDF).contains(status) ? 1 : 2
            guard (0x80...0xEF).contains(status), bytes.count == count,
                bytes.allSatisfy({ $0 < 128 })
            else { throw invalid }
            data.append(status)
            data.append(bytes)
        case let .systemExclusive(status, bytes):
            guard status == 0xF0 || status == 0xF7 else { throw invalid }
            data.append(status)
            try data.appendPayload(bytes)
        case .meta(let meta):
            data.append(0xFF)
            switch meta {
            case .trackName(let bytes):
                data.append(0x03)
                try data.appendPayload(bytes)
            case .marker(let bytes):
                data.append(0x06)
                try data.appendPayload(bytes)
            case .tempo(let us):
                guard us > 0 && us <= 0xFFFFFF else { throw invalid }
                data.append(contentsOf: [
                    0x51, 3, UInt8(us >> 16), UInt8(truncatingIfNeeded: us >> 8),
                    UInt8(truncatingIfNeeded: us),
                ])
            case let .timeSignature(n, power, clocks, scale):
                guard n > 0, power < 16, scale > 0 else { throw invalid }
                data.append(contentsOf: [0x58, 4, n, power, clocks, scale])
            case .endOfTrack:
                data.append(contentsOf: [0x2F, 0])
            case let .other(type, bytes):
                guard type < 128, ![0x03, 0x06, 0x2F, 0x51, 0x58].contains(type) else { throw invalid }
                data.append(type)
                try data.appendPayload(bytes)
            }
        }
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendPayload(_ bytes: Data) throws {
        try appendVLQ(UInt64(bytes.count))
        append(bytes)
    }

    mutating func appendVLQ(_ value: UInt64) throws {
        guard value <= 0x0FFF_FFFF else { throw MIDIWriter.Failure.variableLengthOverflow(value) }
        for shift in [21, 14, 7] where value >> shift != 0 {
            append(UInt8((value >> shift) & 0x7F) | 0x80)
        }
        append(UInt8(value & 0x7F))
    }
}
