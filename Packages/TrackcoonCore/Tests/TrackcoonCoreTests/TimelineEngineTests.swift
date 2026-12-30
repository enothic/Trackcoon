import XCTest
@testable import TrackcoonCore

final class TimelineEngineTests: XCTestCase {
    private typealias Engine = TimelineEngine
    private let engine = Engine()
    private func song(
        _ ticks: UInt64, ppq: UInt16 = 480, us: UInt32 = 500000,
        seven: Bool = false, gap: Engine.Gap = .init()
    ) throws -> Engine.Song {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: .ppq(ticksPerQuarterNote: ppq))
        let events: [MIDIEvent] = [
            .init(tick: 0, kind: .meta(.tempo(microsecondsPerQuarterNote: us))),
            .init(
                tick: 0,
                kind: .meta(
                    .timeSignature(
                        numerator: seven ? 7 : 4, denominatorExponent: seven ? 3 : 2,
                        clocksPerClick: 24, thirtySecondsPerQuarter: 8))),
            .init(tick: ticks, kind: .meta(.endOfTrack)),
        ]
        return try Engine.Song(
            MIDIFile(header: header, tracks: [.init(events: events)]), filename: "Song.mid", gap: gap)
    }

    func testSetlist() throws {
        let s = try engine.build([
            song(160 * 1920, gap: .init(bars: 2)),
            song(185 * 1920, gap: .init(bars: 4)), song(235 * 1920),
        ])
        XCTAssertEqual(s.positions.map { $0.startBar }, [1, 163, 352])
        XCTAssertEqual(s.positions.map { $0.endBar }, [161, 348, 587])
        XCTAssertEqual(s.totalBars, 586)
        XCTAssertEqual(s.totalSeconds, 1172)
    }

    func testMixedResolutionOffsetAndReorder() throws {
        let a = try song(1680, us: 1000000, seven: true, gap: .init(bars: 2))
        let b = try song(3840, ppq: 960)
        let s = try engine.build([a, b], initialOffset: 1)
        XCTAssertEqual(s.ppq, 960)
        XCTAssertEqual(s.positions[0].tickScale, 2)
        XCTAssertEqual(s.positions[1].startBar, 5)
        XCTAssertEqual(s.positions[1].startTick, 14400)
        XCTAssertEqual(s.positions[1].startSeconds, 11)
        XCTAssertEqual(s.totalSeconds, 13)
        let reordered = try engine.build([b, a], initialOffset: 1)
        XCTAssertEqual(reordered.positions[1].startBar, 3)
        XCTAssertEqual(reordered.positions[1].gap.seconds, 7)
        XCTAssertEqual(reordered.totalSeconds, 14.5)
    }

    func testIndependentGapSettings() throws {
        var a = try song(1680, us: 1000000, seven: true, gap: .init(bars: 2, tempo: .previous))
        let b = try song(1920)
        XCTAssertEqual(try engine.build([a, b]).positions[0].gap.seconds, 8)
        a.gap = .init(bars: 2, tempo: .custom(bpm: 120), signature: .previous)
        XCTAssertEqual(try engine.build([a, b]).positions[0].gap.seconds, 3.5)
        a.gap = .init(bars: 2, signature: .custom(numerator: 3, denominator: 4))
        XCTAssertEqual(try engine.build([a, b]).positions[0].gap.seconds, 3)
    }

    func testPartialBarAndDuplicate() throws {
        let a = try song(480)
        let s = try engine.build([a, a])
        XCTAssertEqual(s.positions[0].contentEndTick, 480)
        XCTAssertEqual(s.positions[1].startTick, 1920)
        XCTAssertEqual(s.totalSeconds, 4)
    }

    func testInvalidInputs() throws {
        XCTAssertThrowsError(try engine.build([song(0)]))
        XCTAssertThrowsError(try engine.build([song(1, gap: .init(bars: 1, tempo: .custom(bpm: .nan)))]))
        XCTAssertThrowsError(
            try engine.build([song(1, gap: .init(bars: 1, signature: .custom(numerator: 4, denominator: 3)))]))
        XCTAssertThrowsError(try engine.build([song(1)], initialOffset: .max))
        XCTAssertThrowsError(try engine.build([song(1, ppq: 479), song(1, ppq: 480)]))
        XCTAssertEqual(try engine.build([]).totalBars, 0)
    }
}
