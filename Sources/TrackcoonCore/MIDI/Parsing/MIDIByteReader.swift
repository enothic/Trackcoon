import Foundation

/// All offsets refer to the original file, including inside track chunks.
struct MIDIByteReader {
    private let bytes: [UInt8]
    private(set) var offset: Int
    private let end: Int
    var remaining: Int { end - offset }

    init(_ data: Data) {
        bytes = Array(data)
        offset = 0
        end = data.count
    }

    private init(_ bytes: [UInt8], start: Int, end: Int) {
        self.bytes = bytes
        offset = start
        self.end = end
    }

    private mutating func take(_ count: Int) throws -> Range<Int> {
        guard count >= 0, count <= remaining else {
            throw MIDIError.unexpectedEndOfFile(offset: end)
        }
        let start = offset
        offset += count
        return start..<offset
    }

    mutating func chunk(_ count: Int) throws -> Self {
        let range = try take(count)
        return Self(bytes, start: range.lowerBound, end: range.upperBound)
    }

    mutating func data(_ count: Int) throws -> Data {
        let range = try take(count)
        return Data(bytes[range])
    }

    mutating func byte() throws -> UInt8 {
        guard offset < end else { throw MIDIError.unexpectedEndOfFile(offset: end) }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint16() throws -> UInt16 {
        let high = try byte()
        return try UInt16(high) << 8 | UInt16(byte())
    }

    mutating func uint32() throws -> UInt32 {
        let high = try uint16()
        return try UInt32(high) << 16 | UInt32(uint16())
    }

    mutating func vlq() throws -> Int {
        let start = offset
        var value = 0
        for _ in 0..<4 {
            let b = try byte()
            value = (value << 7) | Int(b & 0x7F)
            if b < 0x80 { return value }
        }
        throw MIDIError.invalidVariableLengthQuantity(offset: start)
    }
}
