import XCTest
@testable import TrackcoonCore

final class MIDIValidatorTests: XCTestCase {
    private func check(
        _ input: [(UInt64, MIDIEvent.Meta)], mode: MIDIAnalyzer.Mode = .automatic,
        timing: MIDITimeDivision = .ppq(ticksPerQuarterNote: 480)
    ) -> MIDIValidationReport {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: timing)
        let track = MIDITrack(events: input.map { MIDIEvent(tick: $0.0, kind: .meta($0.1)) })
        return MIDIValidator().validate(MIDIFile(header: header, tracks: [track]), filename: "Test.mid", mode: mode)
    }

    func testParserIntegration() {
        let bytes = Data([
            77, 84, 104, 100, 0, 0, 0, 6, 0, 0, 0, 1, 1, 224, 77, 84, 114, 107, 0, 0, 0, 5, 131, 96, 255, 47, 0,
        ])
        let report = MIDIValidator().validate(bytes, filename: "Test.mid")
        XCTAssertTrue(report.canMerge)
        XCTAssertEqual(report.analysis?.seconds, 0.5)
        XCTAssertEqual(report.diagnostics.map { $0.code }, [.defaultTempo, .defaultMeter])
        XCTAssertTrue(report.diagnostics.allSatisfy { $0.severity == .info })
    }

    func testDamagedData() {
        let report = MIDIValidator().validate(Data([0, 0, 0, 0]), filename: "Test.mid")
        XCTAssertFalse(report.canMerge)
        XCTAssertEqual(report.diagnostics.first?.byteOffset, 0)
        XCTAssertEqual(report.diagnostics.first?.severity, .error)
    }

    func testInvalidMap() {
        let r = check([
            (10, .tempo(microsecondsPerQuarterNote: 0)),
            (12, .timeSignature(numerator: 0, denominatorExponent: 2, clocksPerClick: 24, thirtySecondsPerQuarter: 8)),
            (480, .endOfTrack),
        ])
        XCTAssertFalse(r.canMerge)
        XCTAssertEqual(r.diagnostics.first?.track, 1)
        XCTAssertEqual(r.diagnostics.first?.tick, 10)
        XCTAssertEqual(r.diagnostics.filter { $0.severity == .error }.map { $0.code }, [.invalidTempo, .invalidMeter])
    }

    func testPrematureEnd() {
        let r = check([(0, .endOfTrack), (1920, .marker(Data("End".utf8)))])
        XCTAssertTrue(r.canMerge)
        XCTAssertEqual(r.analysis?.endTick, 1920)
        XCTAssertTrue(r.diagnostics.contains { $0.code == .boundaryMismatch && $0.severity == .warning })
        XCTAssertTrue(r.diagnostics.contains { $0.code == .prematureEnd })
    }

    func testConflictingTempo() {
        let r = check([
            (0, .tempo(microsecondsPerQuarterNote: 500000)),
            (0, .tempo(microsecondsPerQuarterNote: 1000000)), (480, .endOfTrack),
        ])
        XCTAssertTrue(r.canMerge)
        XCTAssertEqual(r.analysis?.initialBPM, 60)
        XCTAssertEqual(r.diagnostics.first?.code, .conflictingTempo)
    }

    func testBoundaryModes() {
        XCTAssertFalse(check([(0, .endOfTrack)]).canMerge)
        XCTAssertTrue(check([(0, .endOfTrack)], mode: .manual(bars: 2)).canMerge)
        XCTAssertFalse(check([(480, .endOfTrack)], mode: .endMarker).canMerge)
        let r = check([(480, .marker(Data("End".utf8))), (960, .marker(Data("Outro".utf8)))], mode: .endMarker)
        XCTAssertTrue(r.canMerge)
        XCTAssertTrue(r.diagnostics.contains { $0.code == .manualTrim })
    }

    func testUnsupportedTiming() {
        let r = check([(480, .endOfTrack)], timing: .smpte(frameRate: .fps25, ticksPerFrame: 40))
        XCTAssertFalse(r.canMerge)
        XCTAssertEqual(r.diagnostics.first?.code, .unsupportedTiming)
    }
}
