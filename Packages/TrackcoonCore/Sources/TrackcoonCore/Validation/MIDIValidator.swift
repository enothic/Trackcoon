import Foundation

public struct MIDIDiagnostic: Sendable, Equatable {
    public enum Severity: String, Sendable { case error, warning, info }
    public enum Code: String, Sendable {
        case recoveredTail, parseFailure, unsupportedFormat, unsupportedTiming, invalidResolution
        case trackCount, invalidOrder, missingEnd, multipleEnds, prematureEnd
        case invalidTempo, invalidMeter, conflictingTempo, conflictingMeter
        case defaultTempo, defaultMeter, multipleMarkers, boundaryMismatch
        case missingBoundary, invalidLength, emptyTimeline, manualTrim
    }

    public let severity: Severity
    public let code: Code
    public let message: String
    /// One-based track number. Ticks and byte offsets are zero-based.
    public let track: Int?
    public let tick: UInt64?
    public let byteOffset: Int?
}

public struct MIDIValidationReport: Sendable {
    public let diagnostics: [MIDIDiagnostic]
    public let analysis: MIDIAnalysis?
    public var canMerge: Bool {
        analysis != nil && !diagnostics.contains { $0.severity == .error }
    }
}

public struct MIDIValidator: Sendable {
    public init() {}

    public func validate(
        _ data: Data, filename: String,
        mode: MIDIAnalyzer.Mode = .automatic
    ) -> MIDIValidationReport {
        do {
            return validate(try MIDIParser().parse(data), filename: filename, mode: mode)
        } catch {
            var offset: Int?
            var code: MIDIDiagnostic.Code = .parseFailure
            let message: String
            switch error {
            case MIDIError.unexpectedEndOfFile(let p):
                offset = p
                message = "Unexpected end of file or track. Check for truncated data."
            case MIDIError.invalidHeader(let p):
                offset = p
                message = "Invalid MIDI header."
            case MIDIError.invalidTrackChunk(let p):
                offset = p
                message = "Missing or damaged track chunk."
            case MIDIError.invalidVariableLengthQuantity(let p):
                offset = p
                message = "Invalid variable-length value."
            case MIDIError.invalidRunningStatus(let p):
                offset = p
                message = "Missing MIDI status byte."
            case MIDIError.invalidEvent(let p):
                offset = p
                message = "Invalid MIDI event."
            case MIDIError.unsupportedFormat(let format):
                offset = 8
                code = .unsupportedFormat
                message = "MIDI format \(format) is unsupported. Export as Type 0 or 1."
            case MIDIError.invalidTimeDivision:
                offset = 12
                code = .invalidResolution
                message = "Invalid MIDI time division."
            default: message = "Could not read MIDI data."
            }
            let issue = MIDIDiagnostic(
                severity: .error, code: code, message: message,
                track: nil, tick: nil, byteOffset: offset)
            return MIDIValidationReport(diagnostics: [issue], analysis: nil)
        }
    }

    public func validate(
        _ file: MIDIFile, filename: String,
        mode: MIDIAnalyzer.Mode = .automatic
    ) -> MIDIValidationReport {
        var issues: [MIDIDiagnostic] = []
        func add(
            _ level: MIDIDiagnostic.Severity, _ code: MIDIDiagnostic.Code,
            _ text: String, _ track: Int? = nil, _ tick: UInt64? = nil
        ) {
            issues.append(
                .init(
                    severity: level, code: code, message: text,
                    track: track, tick: tick, byteOffset: nil))
        }
        for track in file.recoveredTailOffsets.keys.sorted() {
            issues.append(
                .init(
                    severity: .warning, code: .recoveredTail,
                    message:
                        "Skipped an invalid five-byte delta and five repeated 03 markers. Original file unchanged.",
                    track: track, tick: nil, byteOffset: file.recoveredTailOffsets[track]))
        }
        let count = file.tracks.count
        if count == 0 || count != Int(file.header.trackCount) || (file.header.format == .singleTrack && count != 1) {
            add(.error, .trackCount, "Track count is inconsistent with the MIDI header or format.")
        }
        if file.header.format == .asynchronousTracks {
            add(.error, .unsupportedFormat, "Independent sequences require conversion to Type 0 or 1.")
        }
        switch file.header.timeDivision {
        case .ppq(let ppq):
            if ppq == 0 || ppq > 32767 { add(.error, .invalidResolution, "PPQ must be between 1 and 32767.") }
        case .smpte: add(.error, .unsupportedTiming, "SMPTE timing cannot be merged yet. Export with PPQ timing.")
        }

        var tempos: [UInt64: UInt32] = [:]
        var meters: [UInt64: UInt16] = [:]
        var ends = Set<UInt64>()
        var lastContent: UInt64 = 0
        var lastEOT: UInt64?
        for (index, track) in file.tracks.enumerated() {
            let number = index + 1
            var previous: UInt64 = 0
            var firstEnd: UInt64?
            var reportedTail = false
            for event in track.events {
                let tick = event.tick
                if tick < previous { add(.error, .invalidOrder, "Events are out of order.", number, tick) }
                previous = tick
                if event.kind == .meta(.endOfTrack) {
                    if firstEnd != nil { add(.warning, .multipleEnds, "Repeated End of Track.", number, tick) }
                    firstEnd = firstEnd ?? tick
                    lastEOT = max(lastEOT ?? 0, tick)
                    continue
                }
                if firstEnd != nil && !reportedTail {
                    add(.warning, .prematureEnd, "Events follow End of Track. Review the ending.", number, tick)
                    reportedTail = true
                }
                lastContent = max(lastContent, tick)
                guard case let .meta(meta) = event.kind else { continue }
                switch meta {
                case let .tempo(us):
                    if us == 0 || us > 0xFFFFFF {
                        add(.error, .invalidTempo, "Invalid tempo. Correct the tempo map before merging.", number, tick)
                    } else if let old = tempos.updateValue(us, forKey: tick), old != us {
                        add(
                            .warning, .conflictingTempo, "Different tempos at the same tick. The last event wins.",
                            number, tick)
                    }
                case let .timeSignature(n, power, _, bb):
                    let value = UInt16(n) << 8 | UInt16(power)
                    if n == 0 || power >= 16 || bb != 8 {
                        add(
                            .error, .invalidMeter,
                            "Invalid or unsupported meter. Check the signature and 32nd-note scaling.", number, tick)
                    } else if let old = meters.updateValue(value, forKey: tick), old != value {
                        add(
                            .warning, .conflictingMeter, "Different meters at the same tick. The last event wins.",
                            number, tick)
                    }
                case let .marker(data):
                    let name = String(decoding: data, as: UTF8.self).trimmingCharacters(
                        in: .whitespacesAndNewlines.union(.controlCharacters))
                    if name.lowercased() == "end" { ends.insert(tick) }
                default: break
                }
            }
            if firstEnd == nil { add(.warning, .missingEnd, "Missing End of Track. Check the last event.", number) }
        }
        if tempos[0] == nil {
            add(.info, .defaultTempo, "No initial tempo. Using 120 BPM.", nil, 0)
        }
        if meters[0] == nil { add(.info, .defaultMeter, "No initial meter. Using 4/4.", nil, 0) }
        if ends.count > 1 {
            add(.warning, .multipleMarkers, "Multiple End positions. Marker mode selects the last one.")
        }
        if let end = ends.max(), let eot = lastEOT, end != eot {
            let reason =
                lastContent > end
                ? "Events follow End. Check before trimming." : "No later content. Consider using End."
            add(
                .warning, .boundaryMismatch, "End at tick \(end) differs from End of Track at \(eot). " + reason, nil,
                end)
        }
        guard !issues.contains(where: { $0.severity == .error }) else {
            return MIDIValidationReport(diagnostics: issues, analysis: nil)
        }
        do {
            let analysis = try MIDIAnalyzer().analyze(file, filename: filename, mode: mode)
            if analysis.endTick == 0 {
                add(.error, .emptyTimeline, "Zero duration. Specify a positive length in bars.")
            }
            if analysis.endTick < lastContent {
                add(.warning, .manualTrim, "The selected boundary excludes later events.", nil, analysis.endTick)
            }
            return MIDIValidationReport(diagnostics: issues, analysis: analysis)
        } catch MIDIAnalyzer.Failure.missingBoundary {
            add(.error, .missingBoundary, "Selected ending is missing. Choose Automatic or Manual.")
        } catch {
            add(.error, .invalidLength, "Length cannot be represented at this resolution.")
        }
        return MIDIValidationReport(diagnostics: issues, analysis: nil)
    }
}
