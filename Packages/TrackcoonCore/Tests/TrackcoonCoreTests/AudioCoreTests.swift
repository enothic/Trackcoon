import XCTest
@testable import TrackcoonCore

final class AudioCoreTests: XCTestCase {
    private func wave(_ samples: [Int], channels: Int = 2, bits: Int = 24, float: Bool = false) throws -> URL {
        func le(_ n: Int, _ size: Int = 4) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
        }

        func chunk(_ name: String, _ bytes: Data) -> Data {
            Data(name.utf8) + le(bytes.count) + bytes + Data(repeating: 0, count: bytes.count % 2)
        }
        let step = channels * bits / 8
        var fmt = le(float ? 3 : 1, 2) + le(channels, 2) + le(48000)
        fmt += le(48000 * step) + le(step, 2) + le(bits, 2)
        var bext = Data(count: 602)
        bext.replaceSubrange(338..<346, with: le(4294967300, 8))
        var audio = Data()
        for sample in samples { audio += le(sample, bits / 8) }
        var body = Data("WAVE".utf8) + chunk("JUNK", Data([0])) + chunk("fmt ", fmt)
        body += chunk("bext", bext) + chunk("data", audio)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try (Data("RIFF".utf8) + le(body.count) + body).write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testBWFAndTrailingSilence() throws {
        let url = try wave([-8388608, 0, 0], channels: 1)
        let result = try StereoAnalyzer().analyze(url)
        XCTAssertEqual(result.metadata.timeReference, 4294967300)
        XCTAssertEqual(result.metadata.duration, 3.0 / 48000)
        XCTAssertEqual(result.leftPeak, 1)
        XCTAssertEqual(result.kind, .mono)
        var offsets = [UInt64]()
        try WAVReader(url: url).readBlocks(framesPerBlock: 2) { offset, _ in offsets.append(offset) }
        XCTAssertEqual(offsets, [0, 2])
    }

    func testChannelTypes() throws {
        func kind(_ data: [Int]) throws -> StereoReport.Kind {
            try StereoAnalyzer().analyze(wave(data, bits: 16)).kind
        }
        XCTAssertEqual(try kind([0, 0]), .silent)
        XCTAssertEqual(try kind([0, -100]), .rightOnly)
        XCTAssertEqual(try kind([100, 0]), .leftOnly)
        XCTAssertEqual(try kind([-100, -100]), .dualMono)
        XCTAssertEqual(try kind([10000, 9900, -20000, -19800]), .pannedMono)
        XCTAssertEqual(try kind([10000, -10000, -5000, 5000]), .inverted)
        XCTAssertEqual(try kind([10000, 10010, -10000, -9990]), .nearMono)
    }

    func testLastFrame() throws {
        let data = Array(repeating: 100000, count: 32768) + [0, 20000]
        XCTAssertEqual(try StereoAnalyzer().analyze(wave(data)).kind, .stereo)
    }

    func testDelay() throws {
        let left = [300, -100, 900, 600, 200, -700, 100, -400, 0]
        let data = zip(left, [0] + left).flatMap { [$0.0, $0.1] }
        XCTAssertEqual(try StereoAnalyzer().analyze(wave(data)).delayFrames, 1)
    }

    func testFloatAndInvalidData() throws {
        let value = Int(Float(-0.25).bitPattern)
        let url = try wave([value, value], bits: 32, float: true)
        XCTAssertEqual(try StereoAnalyzer().analyze(url).leftPeak, 0.25)
        XCTAssertThrowsError(try StereoAnalyzer().analyze(wave([Int(Float.nan.bitPattern), 0], bits: 32, float: true)))
        XCTAssertThrowsError(try WAVReader(url: wave([1])))
        let truncated = try Data(contentsOf: url).dropLast()
        try truncated.write(to: url)
        XCTAssertThrowsError(try WAVReader(url: url))
    }

    func testShapedNoiseAndStereoTail() throws {
        var samples = [Int]()
        var seed: UInt64 = 123
        var history = [0, 0, 0, 0]
        for i in 0..<32768 {
            seed = seed &* 6364136223846793005 &+ 1
            let x = Int(seed >> 62) - 2
            let d = x - 4 * history[0] + 6 * history[1] - 4 * history[2] + history[3]
            history = [x, history[0], history[1], history[2]]
            let level = i.isMultiple(of: 3) ? -1000000 : 500000
            samples += [level, level + d]
        }
        XCTAssertEqual(try StereoAnalyzer().analyze(wave(samples)).kind, .ditheredMono)
        samples += [0, 1000]
        XCTAssertNotEqual(try StereoAnalyzer().analyze(wave(samples)).kind, .ditheredMono)
    }

    func testMonoExportAndCollision() throws {
        let source = try wave([-8388608, 8388606, 100, -40, 0, 0])
        let reader = try WAVReader(url: source)
        let cases: [(WAVReader.MonoChannel, [Int])] = [
            (.left, [-8388608, 100, 0]), (.right, [8388606, -40, 0]), (.average, [-1, 30, 0]),
        ]
        for (channel, expected) in cases {
            let dest = source.appendingPathExtension(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dest) }
            try reader.exportMono(to: dest, channel: channel)
            XCTAssertThrowsError(try reader.exportMono(to: dest, channel: .right))
            let result = try WAVReader(url: dest)
            XCTAssertEqual(result.metadata.timeReference, 4294967300)
            var actual = [Int]()
            try result.scan { l, _ in actual.append(Int(l * 8388608)) }
            XCTAssertEqual(actual, expected)
        }
    }

    func testAudioMappingAndAmbiguity() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("06MS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let source = try wave([1, 2])
        for name in ["06MS - OverL", "06MS - OverR", "Tom2"] {
            try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(name + ".wav"))
        }
        let target = AudioMap.Target(id: UUID(), filename: "TT-06", name: "Six")
        let batch = try AudioMap.scan([folder, folder], targets: [target])
        XCTAssertEqual(Set(batch.clips.map(\.key)), ["overl", "overr", "tom2"])
        XCTAssertEqual(batch.clips.count, 3)
        XCTAssertTrue(batch.clips.allSatisfy { $0.target == target.id })
        let other = AudioMap.Target(id: UUID(), filename: "TT-06", name: "Copy")
        let ambiguous = try AudioMap.scan([folder], targets: [target, other])
        XCTAssertTrue(ambiguous.clips.allSatisfy { $0.target == nil })
    }

    func testAudioBeyondBarAndRemoval() throws {
        let header = MIDIHeader(format: .singleTrack, trackCount: 1, timeDivision: .ppq(ticksPerQuarterNote: 480))
        let events: [MIDIEvent] = [.init(tick: 960, kind: .meta(.endOfTrack))]
        let file = MIDIFile(header: header, tracks: [.init(events: events)])
        var song = try TimelineEngine.Song(file, filename: "One.mid", gap: .init(bars: 2))
        let next = try TimelineEngine.Song(file, filename: "Two.mid")
        func position() throws -> UInt64 {
            try TimelineEngine().build([song, next], initialOffset: 1).positions[1].startBar
        }
        for frames in [96000, 96001] {
            let url = try wave(Array(repeating: 0, count: frames), channels: 1, bits: 16)
            let clip = AudioMap.Clip(url: url, metadata: try WAVReader(url: url).metadata, target: nil, lane: "Kick")
            song.audio.append(clip)
            XCTAssertEqual(try position(), frames == 96000 ? 5 : 6)
        }
        song.audio = []
        XCTAssertEqual(try position(), 5)
    }

    @MainActor func testBatchOrderErrorsAndCacheInvalidation() async throws {
        let dual = try wave([9000, 9000, -9000, -9000])
        let replacement = try wave([9000, 0, 0, -9000])
        let missing = dual.appendingPathExtension("missing")
        let urls = [dual, missing, replacement, dual, dual, replacement, dual, dual]
        var received: [StereoAnalyzer.Measurement] = []
        await StereoAnalyzer().analyzeFiles(urls) { batch, completed in
            received.append(contentsOf: batch)
            XCTAssertEqual(completed, received.count)
        }
        XCTAssertEqual(received.map(\.url), urls)
        XCTAssertEqual(received.first?.report?.kind, .dualMono)
        XCTAssertNotNil(received.dropFirst().first?.error)
        // Same path, format, length and modification time, different inode.
        let stamp = try dual.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try Data(contentsOf: replacement).write(to: dual, options: .atomic)
        if let stamp { try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: dual.path) }
        var kind: StereoReport.Kind?
        await StereoAnalyzer().analyzeFiles([dual]) { batch, _ in kind = batch.first?.report?.kind }
        XCTAssertEqual(kind, .stereo)
    }

    @MainActor func testCancelledBatchDoesNotDeliver() async throws {
        let url = try wave([1, 1])
        let task = Task { @MainActor in
            await StereoAnalyzer().analyzeFiles([url]) { _, _ in XCTFail("Cancelled batch delivered results") }
        }
        task.cancel()
        await task.value
    }
}
