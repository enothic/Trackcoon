import XCTest
@testable import TrackcoonCore

final class MIDIParserTests: XCTestCase {
    private let end: [UInt8] = [0, 255, 47, 0]

    private func parse(
        _ tracks: [[UInt8]], format: UInt8 = 0,
        division: UInt16 = 480
    ) throws -> MIDIFile {
        var bytes: [UInt8] = [
            77, 84, 104, 100, 0, 0, 0, 6, 0, format, 0, UInt8(tracks.count),
            UInt8(division >> 8), UInt8(truncatingIfNeeded: division),
        ]
        for track in tracks {
            bytes += [77, 84, 114, 107, 0, 0, 0, UInt8(track.count)]
            bytes += track
        }
        return try MIDIParser().parse(Data(bytes))
    }

    func testTempoAndMeter() throws {
        let track: [UInt8] = [0, 255, 3, 1, 65, 0, 255, 81, 3, 7, 161, 32, 0, 255, 88, 4, 7, 3, 24, 8]
        let file = try parse([track + end])
        XCTAssertEqual(file.header.timeDivision, .ppq(ticksPerQuarterNote: 480))
        XCTAssertEqual(
            file.tracks[0].events.map { $0.kind },
            [
                .meta(.trackName(Data([65]))), .meta(.tempo(microsecondsPerQuarterNote: 500000)),
                .meta(
                    .timeSignature(
                        numerator: 7, denominatorExponent: 3,
                        clocksPerClick: 24, thirtySecondsPerQuarter: 8)), .meta(.endOfTrack),
            ])
    }

    func testIndependentTracksAndRunningStatus() throws {
        let track: [UInt8] = [0, 144, 60, 90, 131, 96, 60, 0, 1, 192, 3, 0, 4]
        let file = try parse([end, track + end], format: 1)
        XCTAssertEqual(file.tracks.count, 2)
        XCTAssertEqual(file.tracks[1].events.map { $0.tick }, [0, 480, 481, 481, 481])
        XCTAssertEqual(file.tracks[1].events[1].kind, .channel(status: 144, data: Data([60, 0])))
        XCTAssertThrowsError(try parse([[0, 192, 3], [0, 4]], format: 1))
    }

    func testPrematureEnd() throws {
        let marker: [UInt8] = [12, 255, 6, 3, 69, 110, 100]
        let track = try parse([end + marker + end]).tracks[0]
        XCTAssertEqual(track.endOfTrackTicks, [0, 12])
        XCTAssertEqual(track.events[1].kind, .meta(.marker(Data("End".utf8))))
    }

    func testSMPTEAndOpaqueEvents() throws {
        let file = try parse([[0, 240, 1, 247, 0, 255, 127, 1, 200]], division: 0xE728)
        XCTAssertEqual(file.header.timeDivision, .smpte(frameRate: .fps25, ticksPerFrame: 40))
        XCTAssertEqual(
            file.tracks[0].events.map { $0.kind },
            [
                .systemExclusive(status: 240, data: Data([247])), .meta(.other(type: 127, data: Data([200]))),
            ])
    }

    func testInvalidHeaders() {
        XCTAssertThrowsError(try parse([end], format: 2))
        XCTAssertThrowsError(try parse([end], division: 0))
        XCTAssertThrowsError(try MIDIParser().parse(Data()))
    }

    func testBoundsAndInvalidEvents() {
        XCTAssertThrowsError(try parse([[0, 255, 6, 2, 65], end], format: 1)) {
            XCTAssertEqual($0 as? MIDIError, .unexpectedEndOfFile(offset: 27))
        }
        XCTAssertThrowsError(try parse([[128, 128, 128, 128, 0]])) {
            XCTAssertEqual($0 as? MIDIError, .invalidVariableLengthQuantity(offset: 22))
        }
        XCTAssertThrowsError(try parse([[0, 255, 81, 2, 0, 1]]))
        XCTAssertThrowsError(try parse([[0, 144, 60, 255]]))
        XCTAssertThrowsError(try parse([[0, 192, 3, 0, 255, 6, 0, 0, 4]]))
    }

    private func damagedExport(extra: [UInt8] = [], marker: UInt8 = 51) -> Data {
        var track: [UInt8] = [0x83, 96, 255, 6, 3, 69, 110, 100]
        track += extra
        track += [143, 255, 235, 251, 0, 255, 6, 2, 48, marker]
        for _ in 0..<4 { track += [0, 255, 6, 2, 48, 51] }
        track += end
        return Data(
            [77, 84, 104, 100, 0, 0, 0, 6, 0, 0, 0, 1, 1, 224, 77, 84, 114, 107, 0, 0, 0, UInt8(track.count)] + track)
    }

    func testKnownTailRecoveryAndStrictMode() throws {
        let data = damagedExport()
        let parser = MIDIParser()
        XCTAssertThrowsError(try parser.parse(data, recoverKnownTails: false))
        let file = try parser.parse(data)
        XCTAssertEqual(file.recoveredTailOffsets, [1: 30])
        XCTAssertEqual(file.tracks[0].events.count, 2)
        XCTAssertEqual(file.tracks[0].endOfTrackTicks, [480])
        let report = MIDIValidator().validate(data, filename: "Test.mid")
        XCTAssertTrue(report.canMerge)
        XCTAssertEqual(report.diagnostics.first?.code, .recoveredTail)
        XCTAssertEqual(report.diagnostics.first?.byteOffset, 30)
        let clean = try parser.parse(MIDIWriter().encode(file), recoverKnownTails: false)
        XCTAssertEqual(clean.tracks, file.tracks)
        XCTAssertTrue(clean.recoveredTailOffsets.isEmpty)
    }

    func testRejectSimilarTail() {
        XCTAssertThrowsError(try MIDIParser().parse(damagedExport(marker: 52)))
        var missingEnd = damagedExport()
        missingEnd[29] = 65
        XCTAssertThrowsError(try MIDIParser().parse(missingEnd))
        XCTAssertThrowsError(try MIDIParser().parse(damagedExport().dropLast()))
    }

    func testRecoveredTempoAndBoundaryOverride() throws {
        let data = damagedExport(extra: [158, 0, 255, 81, 3, 8, 184, 28])
        let file = try MIDIParser().parse(data)
        let analyzer = MIDIAnalyzer()
        XCTAssertEqual(try analyzer.analyze(file, filename: "Test").endTick, 4320)
        XCTAssertEqual(try analyzer.analyze(file, filename: "Test", mode: .endMarker).endTick, 480)
        XCTAssertEqual(try analyzer.analyze(file, filename: "Test", mode: .endOfTrack).endTick, 4320)
        let laterCue = try MIDIParser().parse(damagedExport(extra: [10, 255, 6, 1, 65]))
        XCTAssertEqual(try analyzer.analyze(laterCue, filename: "Test").endTick, 490)
    }
}
