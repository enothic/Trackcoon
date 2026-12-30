import Foundation
@_exported import TrackcoonAudioDSP

public enum AudioMap {
    public struct Target: Sendable {
        public let id: UUID
        public let filename, name: String
        public init(id: UUID, filename: String, name: String) {
            self.id = id
            self.filename = filename
            self.name = name
        }
    }

    public struct Clip: Identifiable, Sendable {
        public var id = UUID()
        public let url: URL
        public let metadata: WAVMetadata
        public var target: UUID?
        public var lane: String
        public var key: String { AudioMap.key(lane) }
    }

    public struct Scan: Sendable {
        public var clips: [Clip] = []
        public var errors: [String] = []
    }

    private static func key(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" }).joined(separator: " ")
    }

    // Only use a single song number. Never infer a song from a microphone suffix like Tom2.
    private static func number(_ text: String) -> Int? {
        let groups = text.split(whereSeparator: { !$0.isNumber })
        return groups.count == 1 ? Int(groups[0]) : nil
    }

    private static func matches(_ text: String, _ targets: [Target]) -> [UUID] {
        let exact = targets.filter { key($0.filename) == key(text) || key($0.name) == key(text) }
        if !exact.isEmpty { return exact.map(\.id) }
        guard let n = number(text), text.first?.isNumber == true || key(text).hasPrefix("tt ") else { return [] }
        return targets.filter { number($0.filename) == n }.map(\.id)
    }

    /// Discover audio files and propose song links. An explicit import target overrides automatic matching.
    public static func scan(_ roots: [URL], targets: [Target], forced: UUID? = nil) throws -> Scan {
        var result = Scan()
        var seen = Set<String>()
        func add(_ url: URL, root: URL) throws {
            try Task.checkCancellation()
            guard ["wav", "wave", "bwf", "rf64", "aiff", "aif"].contains(url.pathExtension.lowercased()),
                seen.insert(url.standardizedFileURL.path).inserted
            else { return }
            do {
                let m = try WAVReader(url: url).metadata
                let stem = url.deletingPathExtension().lastPathComponent
                let parts = stem.components(separatedBy: " - ")
                let prefix = parts.count > 1 ? parts[0] : ""
                var folder = url.deletingLastPathComponent()
                var candidates = Set<UUID>()
                var labels = Set<String>()
                while folder.pathComponents.count >= root.pathComponents.count {
                    labels.insert(key(folder.lastPathComponent))
                    candidates.formUnion(matches(folder.lastPathComponent, targets))
                    if folder.pathComponents.count <= 1 { break }
                    folder.deleteLastPathComponent()
                }
                let fromName = prefix.isEmpty ? [] : matches(prefix, targets)
                candidates.formUnion(fromName)
                let strip =
                    !prefix.isEmpty
                    && (!fromName.isEmpty || labels.contains(key(prefix)) || prefix.first?.isNumber == true)
                let lane = (strip ? parts.dropFirst().joined(separator: " - ") : stem).trimmingCharacters(
                    in: .whitespaces)
                let target = forced ?? (candidates.count == 1 ? candidates.first : nil)
                result.clips.append(Clip(url: url, metadata: m, target: target, lane: lane))
            } catch is CancellationError { throw CancellationError() } catch {
                result.errors.append(url.lastPathComponent + " — " + String(describing: error))
            }
        }
        for root in roots {
            let scope = root.startAccessingSecurityScopedResource()
            defer { if scope { root.stopAccessingSecurityScopedResource() } }
            if (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                var failures = [String]()
                guard
                    let files = FileManager.default.enumerator(
                        at: root, includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants],
                        errorHandler: { url, error in
                            failures.append(url.lastPathComponent + " — " + error.localizedDescription)
                            return true
                        })
                else {
                    result.errors.append(root.path)
                    continue
                }
                while let url = files.nextObject() as? URL {
                    try Task.checkCancellation()
                    if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        try add(url, root: root)
                    }
                }
                result.errors += failures
            } else {
                try add(root, root: root.deletingLastPathComponent())
            }
        }
        result.clips.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
        return result
    }
}
