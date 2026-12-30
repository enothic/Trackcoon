//
//  MIDIError.swift
//  TrackcoonCore
//
//  Created by enoth on 29.12.2026.
//
//  Типизированные ошибки

/// Fatal parsing failures. Offsets are zero-based byte positions in the file.
public enum MIDIError: Error, Sendable, Equatable {
    case unexpectedEndOfFile(offset: Int)
    case invalidHeader(offset: Int)
    case unsupportedFormat(UInt16)
    case invalidTimeDivision(UInt16)
    case invalidTrackChunk(offset: Int)
    case invalidVariableLengthQuantity(offset: Int)
    case invalidRunningStatus(offset: Int)
    case invalidEvent(offset: Int)
}
