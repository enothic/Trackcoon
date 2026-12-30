import XCTest
@testable import TrackcoonCore

final class MIDIAnalyzerTests: XCTestCase {
    private func event(_ tick: UInt64, _ meta: MIDIEvent.Meta) -> MIDIEvent {
        MIDIEvent(tick: tick, kind: .meta(meta))
    }

    private func analyze(_ tracks: [[MIDIEvent]], _ mode: MIDIAnalyzer.Mode = .automatic) throws -> MIDIAnalysis {
        let header = MIDIHeader(
            format: .synchronousTracks, trackCount: UInt16(tracks.count),
            timeDivision: .ppq(ticksPerQuarterNote: 480))
        let file = MIDIFile(header: header, tracks: tracks.map { MIDITrack(events: $0) })
        return try MIDIAnalyzer().analyze(file, filename: "Set.01.mid", mode: mode)
    }

    private var meter: MIDIEvent.Meta {
        .timeSignature(numerator: 7, denominatorExponent: 3, clocksPerClick: 24, thirtySecondsPerQuarter: 8)
    }

    private var end: MIDIEvent.Meta { .marker(Data(" End ".utf8)) }

    func testChangesAcrossTracks() throws {
        let a = try analyze([
            [
                event(0, .trackName(Data("Intro".utf8))),
                event(1920, .tempo(microsecondsPerQuarterNote: 1000000)), event(3600, .endOfTrack),
            ],
            [event(0, .trackName(Data("Click".utf8))), event(1920, meter), event(3600, .endOfTrack)],
        ])
        XCTAssertEqual(a.names, ["Intro", "Click"])
        XCTAssertEqual(a.name, "Intro")
        XCTAssertEqual(a.bars, 2)
        XCTAssertEqual(a.seconds, 5.5, accuracy: 1e-9)
        XCTAssertEqual(a.initialBPM, 120)
        XCTAssertEqual(a.minimumBPM, 60)
        XCTAssertEqual(a.maximumBPM, 120)
        XCTAssertEqual(a.finalBPM, 60)
        XCTAssertEqual(a.meters.last?.meter.denominator, 8)
    }

    func testTrailingSilence() throws {
        let tracks = [[event(1920, end), event(9600, .endOfTrack)]]
        let a = try analyze(tracks)
        XCTAssertEqual(a.name, "Set.01")
        XCTAssertEqual(a.boundary, .endOfTrack)
        XCTAssertEqual(a.bars, 5)
        XCTAssertEqual(try analyze(tracks, .endMarker).bars, 1)
        XCTAssertEqual(a.markers.first?.tick, 1920)
        XCTAssertFalse(a.warnings.isEmpty)
        XCTAssertEqual(try analyze(tracks, .endOfTrack).bars, 5)
    }

    func testPreserveLaterEvents() throws {
        let tracks = [
            [event(1920, end), event(2400, .tempo(microsecondsPerQuarterNote: 250000)), event(3840, .endOfTrack)]
        ]
        XCTAssertEqual(try analyze(tracks).bars, 2)
        XCTAssertEqual(try analyze(tracks, .endMarker).maximumBPM, 120)
    }

    func testPrematureTrackEnd() throws {
        let a = try analyze([[event(0, .endOfTrack), event(1920, end)]])
        XCTAssertEqual(a.endTick, 1920)
        XCTAssertFalse(a.warnings.isEmpty)
    }

    func testManualAndPartialBars() throws {
        let tracks = [[event(1920, meter), event(1921, .endOfTrack)]]
        XCTAssertEqual(try analyze(tracks).bars, 2)
        XCTAssertEqual(try analyze(tracks, .manual(bars: 3)).endTick, 5280)
        XCTAssertEqual(try analyze(tracks, .manual(bars: 1)).meters.count, 1)
        XCTAssertThrowsError(try analyze(tracks, .manual(bars: .max)))
    }

    func testInvalidTempoAndMissingEnd() throws {
        let tracks = [[event(480, .tempo(microsecondsPerQuarterNote: 0))]]
        let a = try analyze(tracks)
        XCTAssertEqual(a.seconds, 0.5)
        XCTAssertEqual(a.boundary, .lastEvent)
        XCTAssertThrowsError(try analyze(tracks, .endMarker))
        XCTAssertThrowsError(try analyze(tracks, .endOfTrack))
    }
}
