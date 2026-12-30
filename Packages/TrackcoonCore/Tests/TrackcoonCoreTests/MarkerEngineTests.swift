import XCTest
@testable import TrackcoonCore

final class MarkerEngineTests: XCTestCase {
    private let engine = MarkerEngine()
    private let timeline = TimelineEngine()
    private func song(
        _ labels: [(UInt64, String)] = [], ppq: UInt16 = 480,
        gap: UInt64 = 0, mode: MIDIAnalyzer.Mode = .automatic
    ) throws -> TimelineEngine.Song {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: .ppq(ticksPerQuarterNote: ppq))
        var events = labels.map { MIDIEvent(tick: $0.0, kind: .meta(.marker(Data($0.1.utf8)))) }
        events.append(.init(tick: UInt64(ppq) * 4, kind: .meta(.endOfTrack)))
        let file = MIDIFile(header: header, tracks: [.init(events: events)])
        return try TimelineEngine.Song(file, filename: "TT.01.mid", mode: mode, gap: .init(bars: gap))
    }

    func testDefaultBoundaryFiltering() throws {
        let a = try song([(0, "Start"), (0, "Intro"), (480, "Start"), (1920, "Outro"), (1920, "End")])
        let markers = try engine.build(timeline.build([a]))
        XCTAssertEqual(markers.map { $0.text }, ["TT.01 START", "Intro", "Start", "TT.01 END", "Outro"])
    }

    func testTemplatesAndLiteralValues() throws {
        var a = try song()
        a.name = "Песня {index}"
        var settings = MarkerEngine.Settings()
        settings.startPattern = "{index:02}. {name} START"
        settings.endPattern = "{index} {filename} END"
        let result = try engine.build(timeline.build([a, a]), settings: settings)
        XCTAssertEqual(result.first?.text, "01. Песня {index} START")
        XCTAssertEqual(result.last?.text, "2 TT.01 END")
    }

    func testNoGapOrdering() throws {
        let a = try song()
        let result = try engine.build(timeline.build([a, a]))
        XCTAssertEqual(result.map { $0.tick }, [0, 1920, 1920, 3840])
        XCTAssertEqual(result.map { $0.origin }, [.start, .end, .start, .end])
        XCTAssertEqual(result.map { $0.songIndex }, [1, 1, 2, 2])
    }

    func testMixedPPQOffsetGapAndDuplicates() throws {
        let a = try song([(0, "TT.01 START"), (480, "A"), (480, "A"), (960, "A")], gap: 2)
        let session = try timeline.build([a, song(ppq: 960)], initialOffset: 1)
        var settings = MarkerEngine.Settings()
        settings.removeOriginalBoundaryMarkers = false
        let result = try engine.build(session, settings: settings)
        XCTAssertEqual(result.map { $0.tick }, [3840, 4800, 5760, 7680, 15360, 19200])
        XCTAssertEqual(result.first?.origin, .start)
    }

    func testSwitchesAndTrim() throws {
        let a = try song([(0, "Start"), (480, "End"), (960, "Late")], mode: .endMarker)
        let session = try timeline.build([a])
        var settings = MarkerEngine.Settings()
        settings.addStartMarker = false
        settings.addEndMarker = false
        settings.removeOriginalBoundaryMarkers = false
        XCTAssertEqual(try engine.build(session, settings: settings).map { $0.text }, ["Start", "End"])
        settings.preserveOriginalMarkers = false
        XCTAssertTrue(try engine.build(session, settings: settings).isEmpty)
        settings.addEndMarker = true
        XCTAssertEqual(try engine.build(session, settings: settings).first?.tick, 1920)
    }

    func testInvalidPatterns() throws {
        let session = try timeline.build([song()])
        var settings = MarkerEngine.Settings()
        for pattern in ["{unknown}", "{name", "name}", "   "] {
            settings.startPattern = pattern
            XCTAssertThrowsError(try engine.build(session, settings: settings))
        }
        settings.addStartMarker = false
        XCTAssertEqual(try engine.build(session, settings: settings).count, 1)
    }

    func testEditedMarkersSurviveReorderAndExport() throws {
        var a = try song([(0, "Start"), (480, "Cue"), (960, "Delete"), (1920, "End")])
        a.markerEdits[.start] = .rename("New START")
        a.markerEdits[.source(480, "Cue")] = .rename("Bridge")
        a.markerEdits[.source(960, "Delete")] = .remove
        var settings = MarkerEngine.Settings()
        settings.removeOriginalBoundaryMarkers = false
        let session = try timeline.build([song(), a])
        let preview = try engine.build(session, settings: settings).filter { $0.songIndex == 2 }
        XCTAssertEqual(preview.map { $0.text }, ["New START", "Bridge", "TT.01 END"])
        let merged = try MIDIMergeEngine().merge(session, settings: settings)
        let result = try MIDIAnalyzer().analyze(merged, filename: "Set")
        XCTAssertEqual(result.markers.suffix(3).map { $0.text }, preview.map { $0.text })
    }
}
