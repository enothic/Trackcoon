import Foundation

/// Builds a Type 1 file with tempo, meter and markers on the conductor track for Pro Tools.
public struct MIDIMergeEngine: Sendable {
    public enum Failure: Error { case emptySession }
    public init() {}

    public func merge(_ session: TimelineEngine.Session,
                      settings: MarkerEngine.Settings = .init()) throws -> MIDIFile {
        guard !session.positions.isEmpty else { throw Failure.emptySession }
        var tempos: [UInt64: UInt32] = [:]
        var meters: [UInt64: MIDIAnalysis.Meter] = [:]

        func setTempo(_ bpm: Double, at tick: UInt64) {
            // Validated BPM values originate from integral MIDI microseconds.
            tempos[tick] = UInt32((60_000_000 / bpm).rounded())
        }
        func insert(_ pause: TimelineEngine.Pause, at tick: UInt64) {
            guard pause.ticks > 0 else { return }
            setTempo(pause.bpm, at: tick)
            meters[tick] = pause.meter
        }
        if let offset = session.offset { insert(offset, at: 0) }
        for position in session.positions {
            let analysis = position.song.analysis
            // Each map includes the effective initial value, even for implicit 120 BPM and 4/4.
            for change in analysis.tempos where change.tick < analysis.endTick {
                setTempo(change.bpm, at: position.startTick + change.tick * position.tickScale)
            }
            for change in analysis.meters where change.tick < analysis.endTick {
                meters[position.startTick + change.tick * position.tickScale] = change.meter
            }
            insert(position.gap, at: position.endTick)
        }

        var conductor: [MIDIEvent] = []
        var previousTempo: UInt32?
        var previousMeter: MIDIAnalysis.Meter?
        for tick in Set(tempos.keys).union(meters.keys).sorted() {
            if let us = tempos[tick], us != previousTempo {
                conductor.append(.init(tick: tick, kind: .meta(.tempo(microsecondsPerQuarterNote: us))))
                previousTempo = us
            }
            if let meter = meters[tick], meter != previousMeter {
                let signature = MIDIEvent.Meta.timeSignature(
                    numerator: UInt8(meter.numerator),
                    denominatorExponent: UInt8(meter.denominator.trailingZeroBitCount),
                    clocksPerClick: 24, thirtySecondsPerQuarter: 8
                )
                conductor.append(.init(tick: tick, kind: .meta(signature)))
                previousMeter = meter
            }
        }
        let preview = try MarkerEngine().build(session, settings: settings)
        let markers = preview.map { MIDIEvent(tick: $0.tick, kind: .meta(.marker(Data($0.text.utf8)))) }
        let end = MIDIEvent(tick: session.totalTicks, kind: .meta(.endOfTrack))
        // Stable ordering keeps END before the next ST at a shared tick.
        conductor.append(contentsOf: markers)
        conductor.sort { $0.tick < $1.tick }
        conductor.append(end)
        let name = MIDIEvent(tick: 0, kind: .meta(.trackName(Data("Trackcoon".utf8))))
        let header = MIDIHeader(format: .synchronousTracks, trackCount: 2,
                                timeDivision: .ppq(ticksPerQuarterNote: session.ppq))
        return MIDIFile(header: header, tracks: [MIDITrack(events: conductor), MIDITrack(events: [name, end])])
    }
}
