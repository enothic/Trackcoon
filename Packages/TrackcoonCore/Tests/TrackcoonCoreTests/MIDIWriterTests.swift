import XCTest
@testable import TrackcoonCore

final class MIDIWriterTests: XCTestCase {
    private let writer = MIDIWriter()
    private func file(_ events: [MIDIEvent], division: MIDITimeDivision = .ppq(ticksPerQuarterNote: 480)) -> MIDIFile {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: division)
        return MIDIFile(header: header, tracks: [MIDITrack(events: events)])
    }

    private func end(_ tick: UInt64) -> MIDIEvent { .init(tick: tick, kind: .meta(.endOfTrack)) }

    func testExactTypeOneBytes() throws {
        let h = MIDIHeader(format: .synchronousTracks, trackCount: 2, timeDivision: .ppq(ticksPerQuarterNote: 480))
        let tempo = MIDIEvent(tick: 0, kind: .meta(.tempo(microsecondsPerQuarterNote: 500000)))
        let cue = MIDIEvent(tick: 128, kind: .meta(.marker(Data("Я".utf8))))
        let input = MIDIFile(header: h, tracks: [.init(events: [tempo, end(480)]), .init(events: [cue, end(480)])])
        let expected = Data([
            77, 84, 104, 100, 0, 0, 0, 6, 0, 1, 0, 2, 1, 224,
            77, 84, 114, 107, 0, 0, 0, 12, 0, 255, 81, 3, 7, 161, 32, 131, 96, 255, 47, 0,
            77, 84, 114, 107, 0, 0, 0, 12, 129, 0, 255, 6, 2, 208, 175, 130, 96, 255, 47, 0,
        ])
        XCTAssertEqual(try writer.encode(input), expected)
    }

    func testSessionOnDisk() throws {
        let source = file([
            .init(
                tick: 0,
                kind: .meta(
                    .timeSignature(
                        numerator: 7, denominatorExponent: 3,
                        clocksPerClick: 24, thirtySecondsPerQuarter: 8))),
            .init(tick: 480, kind: .meta(.marker(Data("Припев".utf8)))), end(1680),
        ])
        let a = try TimelineEngine.Song(source, filename: "Первая.mid", gap: .init(bars: 2))
        let b = try TimelineEngine.Song(
            file([end(3840)], division: .ppq(ticksPerQuarterNote: 960)), filename: "Вторая.mid")
        let session = try TimelineEngine().build([a, b], initialOffset: 1)
        let merged = try MIDIMergeEngine().merge(session)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mid")
        defer { try? FileManager.default.removeItem(at: url) }
        try writer.write(merged, to: url)
        let decoded = try MIDIParser().parse(Data(contentsOf: url))
        XCTAssertEqual(decoded, merged)
        let result = try MIDIAnalyzer().analyze(decoded, filename: "Set.mid")
        XCTAssertEqual(
            result.markers.map { $0.text }, ["Первая START", "Припев", "Первая END", "Вторая START", "Вторая END"])
        XCTAssertEqual(result.seconds, session.totalSeconds, accuracy: 1e-9)
        XCTAssertEqual(result.endTick, session.totalTicks)
    }

    func testVLQBoundaries() throws {
        for tick: UInt64 in [0, 127, 128, 16383, 16384, 2097151, 2097152, 268435455] {
            let input = file([end(tick)])
            XCTAssertEqual(try MIDIParser().parse(writer.encode(input)), input)
        }
        XCTAssertThrowsError(try writer.encode(file([end(268435456)])))
    }

    func testOpaqueEventsAndLongText() throws {
        let input = file(
            [
                .init(tick: 0, kind: .meta(.trackName(Data(repeating: 65, count: 128)))),
                .init(tick: 1, kind: .channel(status: 192, data: Data([2]))),
                .init(tick: 1, kind: .systemExclusive(status: 240, data: Data([1, 247]))),
                .init(tick: 2, kind: .meta(.other(type: 127, data: Data([255])))), end(10),
            ], division: .smpte(frameRate: .fps25, ticksPerFrame: 40))
        XCTAssertEqual(try MIDIParser().parse(writer.encode(input)), input)
    }

    func testRejectInvalidEvents() {
        XCTAssertThrowsError(try writer.encode(file([])))
        XCTAssertThrowsError(try writer.encode(file([end(0), end(1)])))
        XCTAssertThrowsError(try writer.encode(file([.init(tick: 2, kind: .meta(.marker(Data()))), end(1)])))
        XCTAssertThrowsError(
            try writer.encode(file([.init(tick: 0, kind: .meta(.tempo(microsecondsPerQuarterNote: 0))), end(1)])))
        XCTAssertThrowsError(try writer.encode(file([end(0)], division: .ppq(ticksPerQuarterNote: 0))))
    }

    func testFailedExportPreservesDestination() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mid")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try writer.encode(file([end(480)]))
        try original.write(to: url)
        XCTAssertThrowsError(try writer.write(file([]), to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
