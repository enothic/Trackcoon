import Foundation
import Darwin

/// Diagnostic only. Only dualMono guarantees sample equality across the entire file.
public struct StereoReport: Sendable {
    public enum Kind: Sendable {
        case mono, silent, leftOnly, rightOnly, dualMono, ditheredMono, pannedMono
        case inverted, nearMono, delayed, stereo, uncertain
    }

    public let kind: Kind
    public let metadata: WAVMetadata
    public let leftPeak, rightPeak: Double
    public let correlation: Double?
    /// Right RMS relative to left in dB.
    public let levelDifferenceDB: Double?
    /// Peak difference after scaling the louder channel to the quieter one.
    public let residualPeak: Double?
    public let differenceRMS: Double?
    /// Positive when right lags left. Only reported for verified shifts.
    public let delayFrames: Int?
}

public struct StereoAnalyzer: Sendable {
    public init() {}

    public func analyze(_ url: URL) throws -> StereoReport {
        let reader = try WAVReader(url: url)
        let info = reader.metadata
        var ll = 0.0, rr = 0.0, lr = 0.0
        var left = 0.0, right = 0.0
        var li = 0, ri = 0, index = 0, active = 0
        var equal = true
        var power = 0.0, lagOne = 0.0, previous = 0.0, maxDifference = 0.0
        var window = 0.0, windowLag = 0.0, stationary = true
        try reader.scan { l, r in
            if abs(l) > left {
                left = abs(l)
                li = index
            }
            if abs(r) > right {
                right = abs(r)
                ri = index
            }
            ll += l * l
            rr += r * r
            lr += l * r
            if info.channels == 2 {
                let d = l - r
                maxDifference = max(maxDifference, abs(d))
                power += d * d
                lagOne += d * previous
                window += d * d
                windowLag += d * previous
                previous = d
                // Reject local bursts and sustained differences without high-pass noise shaping.
                if index % 4096 == 4095 {
                    if window > 4096 * 4e-12 || (window > 4096 * 1e-14 && windowLag > -0.55 * window) {
                        stationary = false
                    }
                    window = 0
                    windowLag = 0
                }
            }
            equal = equal && l == r
            if l != 0 || r != 0 { active += 1 }
            index += 1
        }
        let rms = sqrt(power / Double(max(1, index)))
        let both = ll > 0 && rr > 0
        let correlation = both ? min(1, max(-1, lr / sqrt(ll * rr))) : nil
        let difference = both ? 10 * log10(rr / ll) : nil
        func report(_ kind: StereoReport.Kind, _ residual: Double? = nil, delay: Int? = nil) -> StereoReport {
            StereoReport(
                kind: kind, metadata: info, leftPeak: left, rightPeak: right,
                correlation: correlation, levelDifferenceDB: difference,
                residualPeak: residual,
                differenceRMS: info.channels == 2 ? rms : nil, delayFrames: delay)
        }
        if left == 0 && right == 0 { return report(.silent) }
        if info.channels == 1 { return report(.mono) }
        if left == 0 { return report(.rightOnly) }
        if right == 0 { return report(.leftOnly) }
        if equal { return report(.dualMono, 0) }

        // Conservative heuristic for shaped 24-bit dither, not proof of export history.
        let remaining = index % 4096
        let tailOK =
            window <= Double(remaining) * 9e-12
            && (remaining < 128 || window <= Double(remaining) * 1e-14 || windowLag < -0.5 * window)
        if info.encoding == .pcm && info.bitDepth == 24 && index >= 16384 && stationary && tailOK,
            (correlation ?? 0) > 0.999999, abs(difference ?? 1) < 0.0001,
            rms > 1e-8 && rms < 1.6e-6 && maxDifference < 7e-6,
            lagOne < -0.75 * power && lagOne > -0.99 * power
        {
            return report(.ditheredMono)
        }

        let gain = lr / max(ll, rr)
        let peak = min(left, right)
        let tolerance = info.encoding == .float ? peak * 2e-7 : 1.5 / exp2(Double(info.bitDepth - 1))
        // A peak position suggests a delay. Verify every frame, including both edges.
        let lag = ri - li
        let distance = abs(lag)
        let checkDelay = distance > 0 && distance <= 256 && active >= 8
        var history = [Double](repeating: 0, count: checkDelay ? distance : 0)
        var cursor = 0, shiftedPeak = 0.0, residual = 0.0, energy = 0.0
        let ratio = sqrt(min(ll, rr) / max(ll, rr))
        try reader.scan { l, r in
            let delta = ll >= rr ? r - l * gain : l - r * gain
            residual = max(residual, abs(delta))
            energy += delta * delta
            if checkDelay && shiftedPeak <= tolerance {
                let earlier = history[cursor]
                history[cursor] = lag > 0 ? l : r
                cursor = (cursor + 1) % distance
                let a = lag > 0 ? earlier : l
                let b = lag > 0 ? r : earlier
                shiftedPeak = max(shiftedPeak, abs(ll >= rr ? b - a * ratio : a - b * ratio))
            }
        }
        if active < 2 || peak <= tolerance * 8 { return report(.uncertain, residual) }
        if checkDelay && shiftedPeak <= tolerance && history.allSatisfy({ $0 == 0 }) {
            return report(.delayed, residual, delay: lag)
        }
        let relative = sqrt(energy / min(ll, rr))
        if residual <= tolerance && relative < 0.001 {
            if gain < 0 { return report(.inverted, residual) }
            if abs(difference ?? 0) > 0.0001 { return report(.pannedMono, residual) }
        }
        if relative < 0.01 && residual <= 0.01 * peak { return report(.nearMono, residual) }
        return report(.stereo, residual)
    }
}

// Cache measurements only, never audio. Invalidate on replacement or modification.
private struct ScanStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified, changed: timespec
    init?(_ url: URL) {
        var s = stat()
        guard
            url.withUnsafeFileSystemRepresentation({ path in
                guard let path else { return false }
                return stat(path, &s) == 0
            })
        else { return nil }
        device = s.st_dev
        inode = s.st_ino
        size = s.st_size
        modified = s.st_mtimespec
        changed = s.st_ctimespec
    }

    static func == (a: Self, b: Self) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size && a.modified.tv_sec == b.modified.tv_sec
            && a.modified.tv_nsec == b.modified.tv_nsec && a.changed.tv_sec == b.changed.tv_sec
            && a.changed.tv_nsec == b.changed.tv_nsec
    }
}

private actor ReportCache {
    static let shared = ReportCache()
    private var entries: [URL: (ScanStamp, StereoReport)] = [:]
    func lookup(_ url: URL, _ stamp: ScanStamp) -> StereoReport? {
        guard let entry = entries[url], entry.0 == stamp else { return nil }
        return entry.1
    }

    func store(_ report: StereoReport, _ url: URL, _ stamp: ScanStamp) {
        if entries.count >= 2048, let first = entries.keys.first { entries.removeValue(forKey: first) }
        entries[url] = (stamp, report)
    }
}

public extension StereoAnalyzer {
    struct Measurement: Sendable {
        public let url: URL
        public let report: StereoReport?
        public let error: String?
    }

    private func measure(_ url: URL) async -> Measurement {
        do {
            try Task.checkCancellation()
            let stamp = ScanStamp(url)
            if let stamp, let cached = await ReportCache.shared.lookup(url, stamp) {
                return Measurement(url: url, report: cached, error: nil)
            }
            let report = try analyze(url)
            if let stamp {
                guard ScanStamp(url) == stamp else {
                    return Measurement(url: url, report: nil, error: "File changed during analysis. Retry.")
                }
                await ReportCache.shared.store(report, url, stamp)
            }
            return Measurement(url: url, report: report, error: nil)
        } catch let error as WAVError {
            return Measurement(url: url, report: nil, error: "WAV error — \(error)")
        } catch { return Measurement(url: url, report: nil, error: error.localizedDescription) }
    }

    /// Parallel readers with ordered delivery. Batch UI updates for cache hits.
    func analyzeFiles(_ urls: [URL], receive: @MainActor @Sendable ([Measurement], Int) -> Void) async {
        let limit = min(6, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        await withTaskGroup(of: (Int, Measurement).self) { group in
            var submitted = 0, delivered = 0
            var waiting = [Int: Measurement]()
            var ready = [Measurement]()
            var last = ContinuousClock.now
            while !Task.isCancelled && delivered < urls.count {
                while submitted < urls.count && submitted < delivered + limit {
                    let i = submitted
                    group.addTask { (i, await measure(urls[i])) }
                    submitted += 1
                }
                guard let (index, item) = await group.next(), !Task.isCancelled else { break }
                waiting[index] = item
                while let next = waiting.removeValue(forKey: delivered) {
                    ready.append(next)
                    delivered += 1
                }
                if !ready.isEmpty
                    && (delivered == urls.count || ready.count >= 128 || last.duration(to: .now) >= .milliseconds(90))
                {
                    await receive(ready, delivered)
                    ready.removeAll(keepingCapacity: true)
                    last = .now
                }
            }
            group.cancelAll()
        }
    }
}
