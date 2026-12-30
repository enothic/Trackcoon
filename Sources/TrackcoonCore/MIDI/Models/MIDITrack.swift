//
//  MIDITrack.swift
//  TrackcoonCore
//
//  Created by enoth on 29.12.2026.
//
//  Дорожка и её события

public struct MIDITrack: Sendable, Equatable {
    /// Original file order, including events after an unexpected End of Track.
    public let events: [MIDIEvent]

    public init(events: [MIDIEvent]) {
        self.events = events
    }

    public var endOfTrackTicks: [UInt64] {
        events.compactMap { event in
            event.kind == .meta(.endOfTrack) ? event.tick : nil
        }
    }
}
