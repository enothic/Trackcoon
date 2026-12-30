import Foundation

public struct TimelineEngine: Sendable {
    public typealias Meter = MIDIAnalysis.Meter
    public enum Tempo: Sendable { case previous, next, custom(bpm: Double) }
    public enum Signature: Sendable { case previous, next, custom(numerator: Int, denominator: Int) }
    public struct Gap: Sendable {
        public var bars: UInt64
        public var tempo: Tempo
        public var signature: Signature
        public init(bars: UInt64 = 0, tempo: Tempo = .next, signature: Signature = .next) {
            self.bars = bars
            self.tempo = tempo
            self.signature = signature
        }
    }

    public enum Failure: Error {
        case invalidSource([MIDIDiagnostic]), invalidTempo, invalidMeter, incompatiblePPQ, overflow
    }

    public struct Song: Sendable {
        public let analysis: MIDIAnalysis
        public let ppq: UInt16
        public let diagnostics: [MIDIDiagnostic]
        public let filename: String
        public var audio: [AudioMap.Clip] = []
        public var audioDuration: Double { audio.map { $0.metadata.duration }.max() ?? 0 }
        public var name: String
        public var gap: Gap
        public var markerEdits: [MarkerEngine.ID: MarkerEngine.Edit] = [:]

        public init(
            _ file: MIDIFile, filename: String, mode: MIDIAnalyzer.Mode = .automatic,
            gap: Gap = Gap()
        ) throws {
            let report = MIDIValidator().validate(file, filename: filename, mode: mode)
            guard report.canMerge, let result = report.analysis,
                case let .ppq(value) = file.header.timeDivision
            else {
                throw Failure.invalidSource(report.diagnostics)
            }
            analysis = result
            diagnostics = report.diagnostics
            self.filename = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            name = result.name
            ppq = value
            self.gap = gap
        }
    }

    public struct Pause: Sendable {
        public let bars: UInt64
        public let ticks: UInt64
        public let seconds: Double
        public let bpm: Double
        public let meter: Meter
    }

    public struct Position: Sendable {
        public let song: Song
        public let startBar: UInt64
        public let endBar: UInt64
        public let startTick: UInt64
        public let contentEndTick: UInt64
        public let endTick: UInt64
        public let startSeconds: Double
        public let endSeconds: Double
        public let tickScale: UInt64
        public let gap: Pause
    }

    public struct Session: Sendable {
        public let ppq: UInt16
        public let offset: Pause?
        public let positions: [Position]
        public let totalBars: UInt64
        public let totalTicks: UInt64
        public let totalSeconds: Double
    }

    public init() {}

    private func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let result = a.addingReportingOverflow(b)
        guard !result.overflow else { throw Failure.overflow }
        return result.partialValue
    }

    private func multiply(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let result = a.multipliedReportingOverflow(by: b)
        guard !result.overflow else { throw Failure.overflow }
        return result.partialValue
    }

    // Exact common grid. The high bit of the SMF division field is reserved for SMPTE.
    private func common(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        var x = a
        var y = b
        while y != 0 { (x, y) = (y, x % y) }
        let value = try multiply(a / x, b)
        guard value <= 32767 else { throw Failure.incompatiblePPQ }
        return value
    }

    private func settings(_ song: Song, next: Song?) throws -> (Double, Meter) {
        let analysis = song.analysis
        let bpm: Double
        switch song.gap.tempo {
        case .previous: bpm = analysis.finalBPM
        case .next: bpm = next?.analysis.initialBPM ?? analysis.finalBPM
        case .custom(let value):
            let us = (60_000_000 / value).rounded()
            guard us.isFinite, us >= 1, us <= 0xFFFFFF else { throw Failure.invalidTempo }
            bpm = 60_000_000 / us
        }
        let meter: Meter
        switch song.gap.signature {
        case .previous: meter = analysis.meters.last!.meter
        case .next: meter = next?.analysis.meters.first?.meter ?? analysis.meters.last!.meter
        case .custom(let n, let d):
            guard (1...255).contains(n), (1...32768).contains(d), d.nonzeroBitCount == 1 else {
                throw Failure.invalidMeter
            }
            meter = Meter(numerator: n, denominator: d)
        }
        return (bpm, meter)
    }

    /// Rebuild from the current order. Bar numbers start at one, ticks at zero.
    public func build(_ songs: [Song], initialOffset: UInt64 = 0) throws -> Session {
        guard let first = songs.first else {
            return Session(ppq: 480, offset: nil, positions: [], totalBars: 0, totalTicks: 0, totalSeconds: 0)
        }

        var grid: UInt64 = 1
        var gaps: [(Double, Meter)] = []
        for (i, song) in songs.enumerated() {
            grid = try common(grid, UInt64(song.ppq))
            let next = i + 1 < songs.count ? songs[i + 1] : nil
            let pair =
                song.gap.bars == 0
                ? (song.analysis.finalBPM, song.analysis.meters.last!.meter)
                : try settings(song, next: next)
            gaps.append(pair)
            for m in [song.analysis.meters.first!.meter, song.analysis.meters.last!.meter, pair.1] {
                grid = try common(grid, UInt64(max(1, m.denominator / 4)))
            }
        }

        func barLength(_ meter: Meter) -> UInt64 {
            grid * 4 * UInt64(meter.numerator) / UInt64(meter.denominator)
        }

        func seconds(_ ticks: UInt64, _ bpm: Double) -> Double {
            Double(ticks) / Double(grid) * 60 / bpm
        }

        func pause(_ bars: UInt64, _ bpm: Double, _ meter: Meter) throws -> Pause {
            let ticks = try multiply(bars, barLength(meter))
            return Pause(bars: bars, ticks: ticks, seconds: seconds(ticks, bpm), bpm: bpm, meter: meter)
        }
        let intro = try pause(initialOffset, first.analysis.initialBPM, first.analysis.meters[0].meter)
        var bar = try add(1, initialOffset)
        var tick = intro.ticks
        var time = intro.seconds
        var positions: [Position] = []
        for (i, song) in songs.enumerated() {
            let a = song.analysis
            let scale = grid / UInt64(song.ppq)
            let contentEnd = try add(tick, multiply(a.endTick, scale))
            // A meter change resets the bar grid. Pad only the final partial bar.
            let last = a.meters.last!
            let length = barLength(last.meter)
            let remainder = try multiply(a.endTick - last.tick, scale) % length
            let padding = remainder == 0 ? 0 : length - remainder
            // Finish the current bar before extending the final tempo and meter.
            let aligned = a.seconds + seconds(padding, a.finalBPM)
            let barSeconds = seconds(length, a.finalBPM)
            // Longer linked audio pushes the next song forward by whole bars at the final tempo.
            let overrun = max(0, song.audioDuration - aligned)
            guard let extra = UInt64(exactly: (overrun / barSeconds).rounded(.up)) else { throw Failure.overflow }
            let end = try add(contentEnd, add(padding, multiply(extra, length)))
            let endBar = try add(bar, add(a.bars, extra))
            let endTime = time + aligned + Double(extra) * barSeconds
            let gap = try pause(song.gap.bars, gaps[i].0, gaps[i].1)
            positions.append(
                Position(
                    song: song, startBar: bar, endBar: endBar, startTick: tick,
                    contentEndTick: contentEnd, endTick: end, startSeconds: time,
                    endSeconds: endTime, tickScale: scale, gap: gap))
            bar = try add(endBar, gap.bars)
            tick = try add(end, gap.ticks)
            time = endTime + gap.seconds
        }
        return Session(
            ppq: UInt16(grid), offset: initialOffset == 0 ? nil : intro,
            positions: positions, totalBars: bar - 1, totalTicks: tick, totalSeconds: time)
    }
}
