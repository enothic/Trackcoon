import XCTest
@testable import TrackcoonCore

final class MIDIMergeEngineTests: XCTestCase {
    private let engine = MIDIMergeEngine()
    private let timeline = TimelineEngine()

    private func song(
        _ name: String, ppq: UInt16 = 480, changing: Bool = false,
        gap: TimelineEngine.Gap = .init()
    ) throws -> TimelineEngine.Song {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: .ppq(ticksPerQuarterNote: ppq))
        let q = UInt64(ppq)
        var events: [MIDIEvent] = [.init(tick: q, kind: .meta(.marker(Data("Cue".utf8))))]
        if changing {
            events.append(.init(tick: 4 * q, kind: .meta(.tempo(microsecondsPerQuarterNote: 1000000))))
            events.append(
                .init(
                    tick: 4 * q,
                    kind: .meta(
                        .timeSignature(
                            numerator: 7, denominatorExponent: 3,
                            clocksPerClick: 24, thirtySecondsPerQuarter: 8))))
        }
        events.append(.init(tick: changing ? 15 * q / 2 : 4 * q, kind: .meta(.endOfTrack)))
        let file = MIDIFile(header: header, tracks: [.init(events: events)])
        return try TimelineEngine.Song(file, filename: name, gap: gap)
    }

    func testMixedGridAndCustomGap() throws {
        let gap = TimelineEngine.Gap(
            bars: 2, tempo: .custom(bpm: 150), signature: .custom(numerator: 3, denominator: 4))
        let s = try timeline.build(
            [song("А.mid", changing: true, gap: gap), song("B.mid", ppq: 960)], initialOffset: 1)
        let file = try engine.merge(s)
        XCTAssertEqual(file.header.format, .synchronousTracks)
        XCTAssertEqual(file.header.timeDivision, .ppq(ticksPerQuarterNote: 960))
        XCTAssertEqual(file.header.trackCount, 2)
        XCTAssertEqual(file.tracks.count, 2)
        for track in file.tracks { XCTAssertEqual(track.endOfTrackTicks, [20640]) }
        let report = MIDIValidator().validate(file, filename: "Set.mid")
        XCTAssertTrue(report.canMerge)
        let a = try XCTUnwrap(report.analysis)
        XCTAssertEqual(a.tempos.map { $0.tick }, [0, 7680, 11040, 16800])
        XCTAssertEqual(a.tempos.map { $0.bpm }, [120, 60, 150, 120])
        XCTAssertEqual(a.meters.map { $0.meter.numerator }, [4, 7, 3, 4])
        XCTAssertEqual(a.meters.map { $0.meter.denominator }, [4, 8, 4, 4])
        XCTAssertEqual(a.seconds, 11.9, accuracy: 1e-9)
        XCTAssertEqual(a.seconds, s.totalSeconds, accuracy: 1e-9)
        XCTAssertEqual(a.bars, s.totalBars)
        XCTAssertEqual(a.markers.map { $0.tick }, [3840, 4800, 11040, 16800, 17760, 20640])
        XCTAssertEqual(a.markers.first?.text, "А START")
    }

    func testNoGapAndPreviewParity() throws {
        let s = try timeline.build([song("A", changing: true), song("B")])
        var settings = MarkerEngine.Settings()
        settings.startPattern = "{index:02}. {name} START"
        let file = try engine.merge(s, settings: settings)
        let preview = try MarkerEngine().build(s, settings: settings)
        let a = try MIDIAnalyzer().analyze(file, filename: "Set")
        XCTAssertEqual(a.markers.map { $0.text }, preview.map { $0.text })
        XCTAssertEqual(a.markers.map { $0.tick }, preview.map { $0.tick })
        XCTAssertEqual(a.finalBPM, 120)
        XCTAssertEqual(a.meters.last?.meter.numerator, 4)
    }

    func testProToolsLayoutAfterWriting() throws {
        let session = try timeline.build([song("A"), song("B")])
        let data = try MIDIWriter().encode(engine.merge(session))
        let file = try MIDIParser().parse(data)
        let cues = file.tracks[0].events.filter { event in
            if case .meta(.marker(_)) = event.kind { return true }
            return false
        }
        let expected = try MarkerEngine().build(session).map {
            MIDIEvent(tick: $0.tick, kind: .meta(.marker(Data($0.text.utf8))))
        }
        XCTAssertEqual(cues, expected)
        XCTAssertEqual(cues.count, 6)
        XCTAssertEqual(
            file.tracks[1].events,
            [
                .init(tick: 0, kind: .meta(.trackName(Data("Trackcoon".utf8)))),
                .init(tick: session.totalTicks, kind: .meta(.endOfTrack)),
            ])
    }

    func testDeduplicationAndTrailingGap() throws {
        let a = try song("A", gap: .init(bars: 1))
        let s = try timeline.build([a, a], initialOffset: 1)
        let file = try engine.merge(s)
        XCTAssertEqual(
            file.tracks[0].events.filter { event in
                if case .meta(.marker(_)) = event.kind { return false }
                return true
            }.map { $0.tick }, [0, 0, 9600])
        XCTAssertEqual(file.tracks[1].endOfTrackTicks, [9600])
    }

    func testDisabledMarkers() throws {
        var settings = MarkerEngine.Settings()
        settings.addStartMarker = false
        settings.addEndMarker = false
        settings.preserveOriginalMarkers = false
        let file = try engine.merge(timeline.build([song("A")]), settings: settings)
        XCTAssertEqual(file.tracks[0].events.map { $0.tick }, [0, 0, 1920])
        XCTAssertEqual(file.tracks[1].endOfTrackTicks, [1920])
    }

    func testInvalidRequests() throws {
        XCTAssertThrowsError(try engine.merge(timeline.build([])))
        var settings = MarkerEngine.Settings()
        settings.endPattern = "{missing}"
        XCTAssertThrowsError(try engine.merge(timeline.build([song("A")]), settings: settings))
    }
}
