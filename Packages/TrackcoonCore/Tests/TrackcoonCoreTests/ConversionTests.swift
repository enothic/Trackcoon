import XCTest
@testable import TrackcoonCore

final class ConversionTests: XCTestCase, @unchecked Sendable {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func source(
        _ root: URL, name: String = "test", rate: Int = 48000, depth: AudioDepth = .pcm16,
        samples: [Int], channels: Int = 1
    ) throws -> AudioMap.Clip {
        let url = root.appendingPathComponent(name + ".wav")
        let format = AudioFormat(rate: rate, depth: depth)
        var bytes = try format.header(frames: UInt64(samples.count / channels), channels: channels)
        for sample in samples {
            for j in 0..<(depth.bits / 8) { bytes.append(UInt8(truncatingIfNeeded: sample >> (8 * j))) }
        }
        if bytes.count % 2 != 0 { bytes.append(0) }
        try bytes.write(to: url)
        return .init(url: url, metadata: try WAVReader(url: url).metadata, target: UUID(), lane: "Kick")
    }

    private func read(_ url: URL) throws -> [Double] {
        var result = [Double]()
        try WAVReader(url: url).scan { l, _ in result.append(l) }
        return result
    }

    func testImpulseAndRatePairs() async throws {
        let root = try folder()
        for (src, dst) in [(48000, 44100), (44100, 48000), (96000, 44100), (192000, 44100), (44100, 192000)] {
            var samples = [Int](repeating: 0, count: src)
            samples[src / 2] = 16000
            samples[src - 4] = 16000
            let clip = try source(root, name: "\(src)-\(dst)", rate: src, samples: samples)
            var o = ConversionOptions()
            o.rate = .fixed
            o.fixedRate = dst
            o.depth = .fixed
            o.fixedDepth = .float
            let output = root.appendingPathComponent(UUID().uuidString)
            try await AudioRender.convert([clip], mono: [:], to: output, options: o) { _ in }
            let values = try read(output.appendingPathComponent(clip.url.lastPathComponent))
            XCTAssertEqual(values.count, dst)
            XCTAssertEqual(
                values.prefix(dst - 100).firstIndex(of: values.prefix(dst - 100).max()!), dst / 2, "\(src) → \(dst)")
            XCTAssertGreaterThan(values.suffix(100).max()!, 0.05)
        }
    }

    func testMixedTimelineAndGap() async throws {
        let root = try folder()
        let a = try source(root, name: "a", samples: Array(repeating: 1000, count: 4800))
        let b = try source(root, name: "b", rate: 44100, depth: .pcm24, samples: [-8388608, 0, 8388607])
        let dst = root.appendingPathComponent("mix")
        try await AudioRender.export([a, b], starts: [a.target!: 0.1, b.target!: 0.3], mono: [:], to: dst) { _ in }
        let url = dst.appendingPathComponent("Kick.wav")
        let m = try WAVReader(url: url).metadata
        XCTAssertEqual(m.sampleRate, 44100)
        XCTAssertEqual(m.bitDepth, 24)
        let x = try read(url)
        XCTAssertEqual(x.count, 13233)
        XCTAssertTrue(x[0..<4410].allSatisfy { $0 == 0 })
        XCTAssertTrue(x[8820..<13230].allSatisfy { $0 == 0 })
        XCTAssertEqual(x.suffix(3), [-1, 0, 8388607.0 / 8388608])
    }

    func testAIFFMonoAndPrecision() async throws {
        let root = try folder()
        let a = try source(root, samples: [0, -32768, 1, 1, 2, 32767], channels: 2)
        var o = ConversionOptions()
        o.aiff = true
        o.depth = .fixed
        o.fixedDepth = .pcm24
        let dst = root.appendingPathComponent("out")
        try await AudioRender.convert([a], mono: [a.id: 1], to: dst, options: o) { _ in }
        let file = dst.appendingPathComponent("test.aiff")
        XCTAssertEqual(try read(file), [-1, 1.0 / 32768, 32767.0 / 32768])
        XCTAssertEqual(try WAVReader(url: file).metadata.sampleRate, 48000)
        XCTAssertEqual(try AudioMap.scan([dst], targets: []).clips.count, 1)
    }

    func testClippingRollback() async throws {
        let root = try folder()
        let a = try source(root, depth: .float, samples: [Int(Float(1.25).bitPattern)])
        var o = ConversionOptions()
        o.depth = .fixed
        let dst = root.appendingPathComponent("out")
        do {
            try await AudioRender.convert([a], mono: [:], to: dst, options: o) { _ in }
            XCTFail("Expected clipping")
        } catch ConversionError.clipping {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.path))
        XCTAssertEqual(try read(a.url), [1.25])
        o.gainDB = -6
        try await AudioRender.convert([a], mono: [:], to: dst, options: o) { _ in }
        XCTAssertEqual(try read(dst.appendingPathComponent("test.wav"))[0], 0.626484, accuracy: 0.00001)
    }

    func testRF64Sparse() throws {
        let root = try folder()
        let url = root.appendingPathComponent("large.wav")
        let frames: UInt64 = 1 << 30
        let h = try AudioFormat(rate: 48000, depth: .pcm24).header(frames: frames, channels: 2)
        try h.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(h.count) + frames * 6)
        try file.close()
        XCTAssertEqual(try WAVReader(url: url).metadata.frames, frames)
    }

    func testDitherAndFiltering() async throws {
        let root = try folder()
        let silence = try source(root, name: "quiet", depth: .pcm24, samples: Array(repeating: 0, count: 32768))
        var o = ConversionOptions()
        o.depth = .fixed
        o.fixedDepth = .pcm16
        let folder = root.appendingPathComponent("dither")
        try await AudioRender.convert([silence], mono: [:], to: folder, options: o) { _ in }
        let noise = try read(folder.appendingPathComponent("quiet.wav")).map { $0 * 32768 }
        XCTAssertLessThan(abs(noise.reduce(0, +) / Double(noise.count)), 0.03)
        XCTAssertEqual(noise.map { $0 * $0 }.reduce(0, +) / Double(noise.count), 0.25, accuracy: 0.03)
        o.rate = .fixed
        o.fixedDepth = .float
        for frequency in [1000, 23000] {
            let wave = (0..<48000).map {
                Int((sin(2 * Double.pi * Double(frequency) * Double($0) / 48000) * 4000000).rounded())
            }
            let tone = try source(root, name: "tone\(frequency)", depth: .pcm24, samples: wave)
            let dest = root.appendingPathComponent("converted\(frequency)")
            try await AudioRender.convert([tone], mono: [:], to: dest, options: o) { _ in }
            let result = try read(dest.appendingPathComponent(tone.url.lastPathComponent))
            let section = result[4410..<39690]
            let rms = sqrt(section.reduce(0) { $0 + $1 * $1 } / Double(section.count))
            if frequency == 1000 {
                XCTAssertEqual(rms, 4000000.0 / 8388608 / sqrt(2), accuracy: 0.0001)
            } else {
                XCTAssertLessThan(rms, 0.00001)
            }
        }
    }

    func testCopySkipAndCollision() async throws {
        let root = try folder()
        let a = try source(root, samples: [-1, 2, -3])
        let dst = root.appendingPathComponent("out")
        try await AudioRender.convert([a], mono: [:], to: dst, options: .init()) { _ in }
        XCTAssertEqual(try Data(contentsOf: a.url), try Data(contentsOf: dst.appendingPathComponent("test.wav")))
        for (clips, skip) in [([a], true), ([a, a], false)] {
            let target = root.appendingPathComponent(UUID().uuidString)
            do {
                try await AudioRender.convert(clips, mono: [:], to: target, options: .init(), skipMatching: skip) { _ in
                }
                XCTFail("Unexpected output")
            } catch is AudioRender.Failure {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }
}
