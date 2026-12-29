import Foundation

/// Paladala's native adaptation of MrTangLuyao/Bilibili-thread-ripper.
/// The original project's MIT notice is bundled as BTR-LICENSE.
struct BTRSettings: Sendable {
    static let enabledKey = "paladala.btrEnabled"
    static let threadsKey = "paladala.btrThreads"
    static let lastManualKey = "paladala.btrLastManualThreads"
    static let manualRange = 1...8

    let enabled: Bool
    let manualLimit: Int?

    // Read once per segment. Zero is the existing auto preference.
    init(defaults: UserDefaults) {
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let count = defaults.integer(forKey: Self.threadsKey)
        manualLimit = count == 0 ? nil : Self.clampedManualCount(count)
    }

    static func clampedManualCount(_ count: Int) -> Int {
        min(manualRange.upperBound, max(manualRange.lowerBound, count))
    }
}

/// Per-track feedback. AVPlayer owns the buffer, so measure download time
/// against the presentation duration of the bytes it just requested.
struct BTRAdaptiveLimit {
    private(set) var limit = 6
    private var backoffUntil: ContinuousClock.Instant?

    mutating func record(elapsed: TimeInterval, duration: TimeInterval, connections: Int,
                         now: ContinuousClock.Instant = .now) {
        guard duration.isFinite, duration > 0, elapsed > 0,
              connections == limit, backoffUntil.map({ now >= $0 }) ?? true else { return }

        // Keep some room to refill the buffer. The wide gap between the two
        // thresholds prevents small changes in transfer time from oscillating.
        if elapsed >= duration * 0.75 {
            limit = min(BTRSettings.manualRange.upperBound, limit + 2)
        } else if elapsed < duration * 0.30 {
            limit = max(2, limit - 1)
        }
    }

    mutating func backOff(now: ContinuousClock.Instant = .now) {
        limit = max(2, limit / 2)
        backoffUntil = now + .seconds(30)
    }
}

struct BTRSegmentPlan: Sendable {
    let connections: Int
    let chunks: [Range<Int64>]
    let automatic: Bool

    static func canSplit(_ range: Range<Int64>) -> Bool {
        range.upperBound - range.lowerBound >= 512 * 1024
    }

    init?(range: Range<Int64>, settings: BTRSettings, adaptive: BTRAdaptiveLimit) {
        let bytes = range.upperBound - range.lowerBound
        let limit = settings.manualLimit ?? adaptive.limit
        let width = min(limit, Int(bytes / (256 * 1024)))
        // An unsplit range should stream immediately via the ordinary proxy.
        guard settings.enabled, width >= 2 else { return nil }
        connections = width
        automatic = settings.manualLimit == nil

        // A small first response reduces start/seek latency. Split the rest
        // evenly so a 2-connection setting still has two substantial jobs.
        let headEnd = range.lowerBound + 64 * 1024
        let remaining = range.upperBound - headEnd
        let maxPiece: Int64 = 512 * 1024
        let parts = max(Int64(width), (remaining + maxPiece - 1) / maxPiece)
        var ranges = [range.lowerBound..<headEnd]
        var cursor = headEnd
        for index in 0..<parts {
            let size = remaining / parts + (index < remaining % parts ? 1 : 0)
            ranges.append(cursor..<(cursor + size))
            cursor += size
        }
        chunks = ranges
    }
}
