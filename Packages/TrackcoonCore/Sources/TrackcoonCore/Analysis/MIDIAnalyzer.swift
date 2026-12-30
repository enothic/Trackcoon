import Foundation

public struct MIDIAnalysis: Sendable {
    public struct Meter: Equatable, Sendable {
        public let numerator: Int
        public let denominator: Int
    }

    public enum Boundary: Equatable, Sendable { case marker, endOfTrack, lastEvent, manual }
    public let name: String
    public let names: [String]
    public let markers: [(tick: UInt64, text: String)]
    public let tempos: [(tick: UInt64, bpm: Double)]
    public let meters: [(tick: UInt64, meter: Meter)]
    public let endTick: UInt64
    public let boundary: Boundary
    public let seconds: Double
    public let bars: UInt64
    public let warnings: [String]
    public var initialBPM: Double { tempos[0].bpm }
    public var finalBPM: Double { tempos.last!.bpm }
    public var minimumBPM: Double { tempos.map { $0.bpm }.min()! }
    public var maximumBPM: Double { tempos.map { $0.bpm }.max()! }
}

public struct MIDIAnalyzer: Sendable {
    public enum Mode: Sendable { case automatic, endMarker, endOfTrack, manual(bars: UInt64) }
    public enum Failure: Error { case requiresPPQ, missingBoundary, invalidLength, unsupportedFormat }
    public init() {}

    public func analyze(_ file: MIDIFile, filename: String, mode: Mode = .automatic) throws -> MIDIAnalysis {
        guard file.header.format != .asynchronousTracks else { throw Failure.unsupportedFormat }
        guard case let .ppq(resolution) = file.header.timeDivision, resolution > 0 else { throw Failure.requiresPPQ }
        let ppq = UInt64(resolution)
        let events = file.tracks.flatMap { $0.events }.sorted { $0.tick < $1.tick }
        var warnings: [String] = []
        var names: [String] = []
        var markers: [(tick: UInt64, text: String)] = []
        var tempo: [UInt64: UInt32] = [0: 500000]
        var meter: [UInt64: MIDIAnalysis.Meter] = [0: .init(numerator: 4, denominator: 4)]
        func text(_ data: Data) -> String {
            String(decoding: data, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines.union(.controlCharacters))
        }
        if file.tracks.count != Int(file.header.trackCount) { warnings.append("Track count mismatch.") }
        for (index, track) in file.tracks.enumerated() {
            let ends = track.endOfTrackTicks
            if ends.count != 1 || track.events.last?.kind != .meta(.endOfTrack) {
                warnings.append("Track \(index + 1): missing, repeated or premature End of Track.")
            }
        }
        for event in events {
            let tick = event.tick
            guard case let .meta(meta) = event.kind else { continue }
            switch meta {
            case let .trackName(data):
                let value = text(data)
                if !value.isEmpty && !names.contains(value) { names.append(value) }
            case let .marker(data): markers.append((tick, text(data)))
            case let .tempo(us):
                if us > 0 { tempo[tick] = us } else { warnings.append("Zero tempo at tick \(tick) ignored.") }
            case let .timeSignature(n, power, _, _):
                guard n > 0, power < 16 else {
                    warnings.append("Invalid or unsupported meter at tick \(tick) ignored.")
                    continue
                }
                meter[tick] = .init(numerator: Int(n), denominator: 1 << Int(power))
            default: break
            }
        }
        let eot = file.tracks.flatMap { $0.endOfTrackTicks }.max()
        let ends = markers.filter { $0.text.lowercased() == "end" }.map { $0.tick }
        let marker = ends.last
        let last = events.last?.tick ?? 0
        if Set(ends).count > 1 { warnings.append("Multiple End positions. Marker mode uses the last one.") }
        let laterContent = events.contains { $0.tick > (marker ?? last) && $0.kind != .meta(.endOfTrack) }
        if !file.recoveredTailOffsets.isEmpty {
            warnings.append("Skipped malformed trailing delta and five repeated 03 markers during import.")
        }
        if let marker, let eot, marker != eot {
            warnings.append(
                "End at tick \(marker) differs from End of Track at \(eot). "
                    + (laterContent
                        ? "Events follow End. Check before trimming."
                        : "No later content. End may be the intended boundary."))
        }
        let changes = meter.keys.sorted()
        var grid: [(tick: UInt64, meter: MIDIAnalysis.Meter)] = []
        for tick in changes where grid.last?.meter != meter[tick] { grid.append((tick, meter[tick]!)) }
        // A meter change starts a new bar. Count partial bars once, without floating-point drift.
        func barsIn(_ ticks: UInt64, _ m: MIDIAnalysis.Meter) throws -> UInt64 {
            let product = ticks.multipliedReportingOverflow(by: UInt64(m.denominator))
            guard !product.overflow else { throw Failure.invalidLength }
            let unit = ppq * 4 * UInt64(m.numerator)
            return product.partialValue / unit + (product.partialValue % unit == 0 ? 0 : 1)
        }

        func manualTick(_ bars: UInt64) throws -> UInt64 {
            var left = bars
            for (i, point) in grid.enumerated() {
                if i + 1 < grid.count {
                    let next = grid[i + 1].tick
                    let span = try barsIn(next - point.tick, point.meter)
                    if left == span { return next }
                    if left > span {
                        left -= span
                        continue
                    }
                }
                let p = left.multipliedReportingOverflow(by: ppq * 4 * UInt64(point.meter.numerator))
                let d = UInt64(point.meter.denominator)
                guard !p.overflow, p.partialValue % d == 0, p.partialValue / d <= UInt64.max - point.tick else {
                    throw Failure.invalidLength
                }
                return point.tick + p.partialValue / d
            }
            throw Failure.invalidLength
        }
        let end: UInt64
        let source: MIDIAnalysis.Boundary
        switch mode {
        case .automatic:
            // Preserve trailing silence and any events beyond a premature EOT.
            end = last
            source = eot == last ? .endOfTrack : .lastEvent
        case .endMarker:
            guard let marker else { throw Failure.missingBoundary }
            end = marker
            source = .marker
        case .endOfTrack:
            guard let eot else { throw Failure.missingBoundary }
            end = eot
            source = .endOfTrack
        case let .manual(bars):
            end = try manualTick(bars)
            source = .manual
        }
        grid.removeAll { $0.tick != 0 && $0.tick >= end }
        var bars: UInt64 = 0
        for (i, point) in grid.enumerated() {
            let next = i + 1 < grid.count ? grid[i + 1].tick : end
            let total = bars.addingReportingOverflow(try barsIn(next - point.tick, point.meter))
            guard !total.overflow else { throw Failure.invalidLength }
            bars = total.partialValue
        }
        let ticks = tempo.keys.sorted().filter { $0 == 0 || $0 < end }
        var seconds = 0.0
        var tempos: [(UInt64, Double)] = []
        for (i, tick) in ticks.enumerated() {
            let next = i + 1 < ticks.count ? ticks[i + 1] : end
            let us = Double(tempo[tick]!)
            seconds += Double(next - tick) / Double(ppq) * us / 1_000_000
            tempos.append((tick, 60_000_000 / us))
        }
        let fallback = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        return MIDIAnalysis(
            name: names.first ?? fallback, names: names, markers: markers,
            tempos: tempos, meters: grid, endTick: end, boundary: source,
            seconds: seconds, bars: bars, warnings: warnings)
    }
}
