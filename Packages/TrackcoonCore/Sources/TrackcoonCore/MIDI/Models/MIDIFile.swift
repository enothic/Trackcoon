//
//  MIDIFile.swift
//  TrackcoonCore
//
//  Created by enoth on 29.12.2026.
//
//  Полная модель MIDI-файла

public struct MIDIFile: Sendable, Equatable {
    /// Preserve the declared track count for comparison with tracks.count.
    public let header: MIDIHeader
    public let tracks: [MIDITrack]

    /// One-based track number to original byte offset. Import metadata is not serialized.
    public internal(set) var recoveredTailOffsets: [Int: Int] = [:]

    public init(header: MIDIHeader, tracks: [MIDITrack]) {
        self.header = header
        self.tracks = tracks
    }
}
