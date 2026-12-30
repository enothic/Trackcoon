//
//  MIDIHeader.swift
//  TrackcoonCore
//
//  Created by enoth on 29.12.2026.
//
//  Формат MIDI, количество дорожек, временное разрешение

import Foundation

public enum MIDIFormat: UInt16, Sendable, Equatable {
    case singleTrack = 0
    case synchronousTracks = 1
    case asynchronousTracks = 2
}

public enum SMPTEFrameRate: Int8, Sendable, Equatable {
    case fps24 = -24
    case fps25 = -25
    case fps29Drop = -29
    case fps30 = -30

    public var framesPerSecond: Double {
        switch self {
        case .fps24: return 24
        case .fps25: return 25
        case .fps29Drop: return 30_000.0 / 1_001.0
        case .fps30: return 30
        }
    }
}

public enum MIDITimeDivision: Sendable, Equatable {
    case ppq(ticksPerQuarterNote: UInt16)
    case smpte(frameRate: SMPTEFrameRate, ticksPerFrame: UInt8)
}

public struct MIDIHeader: Sendable, Equatable {
    public let format: MIDIFormat
    public let trackCount: UInt16
    public let timeDivision: MIDITimeDivision

    public init(
        format: MIDIFormat,
        trackCount: UInt16,
        timeDivision: MIDITimeDivision
    ) {
        self.format = format
        self.trackCount = trackCount
        self.timeDivision = timeDivision
    }
}
