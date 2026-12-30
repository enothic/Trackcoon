//
//  MIDIEvent.swift
//  TrackcoonCore
//
//  Created by enoth on 29.12.2026.
//
//  Все типы MIDI-событий

import Foundation

/// Position is absolute within the track. Array order breaks ties.
public struct MIDIEvent: Sendable, Equatable {
    public let tick: UInt64
    public let kind: Kind

    public init(tick: UInt64, kind: Kind) {
        self.tick = tick
        self.kind = kind
    }

    public enum Kind: Sendable, Equatable {
        case meta(Meta)
        case channel(status: UInt8, data: Data)
        case systemExclusive(status: UInt8, data: Data)
    }

    public enum Meta: Sendable, Equatable {
        // Keep original text bytes until the encoding is known.
        case trackName(Data)
        case marker(Data)
        case tempo(microsecondsPerQuarterNote: UInt32)
        case timeSignature(numerator: UInt8, denominatorExponent: UInt8,
                           clocksPerClick: UInt8, thirtySecondsPerQuarter: UInt8)
        case endOfTrack
        case other(type: UInt8, data: Data)
    }
}
