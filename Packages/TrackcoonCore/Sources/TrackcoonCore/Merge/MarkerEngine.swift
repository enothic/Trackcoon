import Foundation

/// Combine generated boundaries and edited source markers on the session tick grid.
public struct MarkerEngine: Sendable {
    public struct Settings: Codable, Equatable, Sendable {
        public var addStartMarker = true
        public var startPattern = "{name} START"
        public var addEndMarker = true
        public var endPattern = "{name} END"
        public var preserveOriginalMarkers = true
        public var removeOriginalBoundaryMarkers = true
        public init() {}
    }

    // Keys are local to the song, independent of setlist order and session PPQ.
    public enum ID: Hashable, Sendable { case start, end, source(UInt64, String) }
    public enum Edit: Sendable { case rename(String), remove }

    public struct Marker: Equatable, Sendable {
        public let id: MarkerEngine.ID
        public enum Origin: Sendable { case start, original, end }
        public let tick: UInt64
        public let text: String
        public let songIndex: Int
        public let origin: Origin
    }

    public enum Failure: Error, Equatable {
        case invalidPattern(String)
        case emptyLabel(songIndex: Int)
    }

    private struct Key: Hashable {
        let tick: UInt64
        let text: String
    }

    public init() {}

    // Parse the template once per label. Values containing braces stay literal.
    private func render(_ pattern: String, song: TimelineEngine.Song, index: Int) throws -> String {
        var rest = pattern[...]
        var label = ""
        while let character = rest.popFirst() {
            if character == "}" { throw Failure.invalidPattern(pattern) }
            guard character == "{" else {
                label.append(character)
                continue
            }
            guard let close = rest.firstIndex(of: "}") else { throw Failure.invalidPattern(pattern) }
            switch rest[..<close] {
            case "name": label += song.name
            case "filename": label += song.filename
            case "index": label += String(index)
            case "index:02": label += (index < 10 ? "0" : "") + String(index)
            default: throw Failure.invalidPattern(pattern)
            }
            rest = rest[rest.index(after: close)...]
        }
        label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw Failure.emptyLabel(songIndex: index) }
        return label
    }

    private func isBoundary(_ label: String, tick: UInt64, song: TimelineEngine.Song) -> Bool {
        let value = label.lowercased()
        let names = song.analysis.names + [song.filename, song.name]
        func matches(_ suffix: String) -> Bool {
            value == suffix || names.contains { value == $0.lowercased() + " " + suffix }
        }
        // Recognize the legacy abbreviation on import to avoid duplicate start markers.
        if tick == 0 && (matches("start") || matches("st")) { return true }
        return tick == song.analysis.endTick && matches("end")
    }

    /// Session ticks include initial offset and gaps. Stable ordering preserves END before the next START.
    public func build(_ session: TimelineEngine.Session, settings: Settings = Settings()) throws -> [Marker] {
        var result: [Marker] = []
        var seen = Set<Key>()
        func append(_ tick: UInt64, _ label: String, _ index: Int, _ origin: Marker.Origin, _ id: ID) {
            let text: String
            switch session.positions[index - 1].song.markerEdits[id] {
            case .remove: return
            case .rename(let value): text = value
            case nil: text = label
            }
            guard seen.insert(Key(tick: tick, text: text)).inserted else { return }
            result.append(Marker(id: id, tick: tick, text: text, songIndex: index, origin: origin))
        }
        for (i, position) in session.positions.enumerated() {
            let index = i + 1
            let song = position.song
            if settings.addStartMarker {
                let label = try render(settings.startPattern, song: song, index: index)
                append(position.startTick, label, index, .start, .start)
            }
            if settings.addEndMarker {
                let label = try render(settings.endPattern, song: song, index: index)
                append(position.endTick, label, index, .end, .end)
            }
        }
        if settings.preserveOriginalMarkers {
            for (i, position) in session.positions.enumerated() {
                let song = position.song
                for marker in song.analysis.markers where marker.tick <= song.analysis.endTick {
                    let replaced = marker.tick == 0 ? settings.addStartMarker : settings.addEndMarker
                    if (settings.removeOriginalBoundaryMarkers || replaced)
                        && isBoundary(marker.text, tick: marker.tick, song: song)
                    {
                        continue
                    }

                    // The timeline already checked arithmetic at the largest allowed source tick.
                    let tick = position.startTick + marker.tick * position.tickScale
                    append(tick, marker.text, i + 1, .original, .source(marker.tick, marker.text))
                }
            }
        }
        return result.sorted { $0.tick < $1.tick }
    }
}
