import XCTest
@testable import TrackcoonCore

final class TrackcoonCoreTests: XCTestCase {
    func testCustomStartLabelSurvivesMIDIExport() throws {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: .ppq(ticksPerQuarterNote: 480))
        let end = MIDIEvent(tick: 1920, kind: .meta(.endOfTrack))
        let source = MIDIFile(header: header, tracks: [MIDITrack(events: [end])])
        let song = try TimelineEngine.Song(source, filename: "Opener.mid")
        let session = try TimelineEngine().build([song])
        var settings = MarkerEngine.Settings()
        settings.startPattern = "{index:02}. {name} START"

        let merged = try MIDIMergeEngine().merge(session, settings: settings)
        let bytes = try MIDIWriter().encode(merged)
        let exported = try MIDIParser().parse(bytes, recoverKnownTails: false)
        let analysis = try MIDIAnalyzer().analyze(exported, filename: "Set.mid")

        XCTAssertEqual(analysis.markers.map { $0.text }, ["01. Opener START", "Opener END"])
        XCTAssertEqual(analysis.markers.map { $0.tick }, [0, 1920])
    }
}
