import Foundation

public struct PoolEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: String { ip }
    public let ip: String
    public var port: Int
    public var colo: String
    public var avgLatencyMs: Double
    public var downloadSpeedMBps: Double
    public var lossRate: Double
    public var lastRawLatencyMs: Double
    public var lastRawSpeedMBps: Double
    public var score: Double
    public var testCount: Int
    public var consecutiveFailures: Int
    public var firstSeenAt: Date
    public var lastTestedAt: Date
    public var isPinned: Bool

    public init(
        ip: String,
        port: Int = 443,
        colo: String = "N/A",
        avgLatencyMs: Double,
        downloadSpeedMBps: Double,
        lossRate: Double = 0.0,
        lastRawLatencyMs: Double? = nil,
        lastRawSpeedMBps: Double? = nil,
        score: Double = 0.0,
        testCount: Int = 1,
        consecutiveFailures: Int = 0,
        firstSeenAt: Date = Date(),
        lastTestedAt: Date? = nil,
        isPinned: Bool = false
    ) {
        self.ip = ip
        self.port = port
        self.colo = colo
        self.avgLatencyMs = avgLatencyMs
        self.downloadSpeedMBps = downloadSpeedMBps
        self.lossRate = lossRate
        self.lastRawLatencyMs = lastRawLatencyMs ?? avgLatencyMs
        self.lastRawSpeedMBps = lastRawSpeedMBps ?? downloadSpeedMBps
        self.score = score
        self.testCount = testCount
        self.consecutiveFailures = consecutiveFailures
        self.firstSeenAt = firstSeenAt
        self.lastTestedAt = lastTestedAt ?? firstSeenAt
        self.isPinned = isPinned
    }
}

public struct PoolScorer: Sendable {
    public static let adaptiveSpeedFloorMBps: Double = 0.5

    /// Computes the P90 (90th percentile) using linear interpolation over finite non-negative values.
    public static func percentile90(of values: [Double]) -> Double {
        let valid = values.filter { $0.isFinite && $0 >= 0.0 }.sorted()
        guard !valid.isEmpty else { return 0.0 }
        if valid.count == 1 { return valid[0] }

        let rank = 0.9 * Double(valid.count - 1)
        let lowerIndex = Int(floor(rank))
        let upperIndex = Int(ceil(rank))
        let fraction = rank - Double(lowerIndex)
        return valid[lowerIndex] + fraction * (valid[upperIndex] - valid[lowerIndex])
    }

    /// Computes `speedReferenceMBps` for either manual or adaptive (`max(poolP90, 0.5)`) mode.
    public static func computeSpeedReference(
        entries: [PoolEntry],
        mode: SpeedReferenceMode,
        manualReferenceMBps: Double
    ) -> Double {
        switch mode {
        case .manual:
            if manualReferenceMBps.isFinite && manualReferenceMBps > 0.0 {
                return manualReferenceMBps
            }
            return adaptiveSpeedFloorMBps
        case .adaptive:
            let p90 = percentile90(of: entries.map(\.downloadSpeedMBps))
            return max(p90, adaptiveSpeedFloorMBps)
        }
    }

    /// Pure 0-100 composite score calculation with NaN and division-by-zero guards.
    public static func score(
        downloadSpeedMBps: Double,
        avgLatencyMs: Double,
        lossRate: Double,
        speedReferenceMBps: Double,
        maxLatencyMs: Double,
        speedWeight: Double
    ) -> Double {
        let safeSpeed = downloadSpeedMBps.isFinite ? max(0.0, downloadSpeedMBps) : 0.0
        let safeRef = (speedReferenceMBps.isFinite && speedReferenceMBps > 0.0)
            ? speedReferenceMBps
            : adaptiveSpeedFloorMBps
        let speedNorm = min(safeSpeed / safeRef, 1.0)

        let latencyNorm: Double
        if avgLatencyMs.isFinite && maxLatencyMs.isFinite && maxLatencyMs > 0.0 {
            let safeLatency = max(0.0, avgLatencyMs)
            let latencyScale = min(max(maxLatencyMs, 500.0), 1000.0)
            latencyNorm = max(0.0, min(1.0, 1.0 - safeLatency / latencyScale))
        } else {
            latencyNorm = 0.0
        }

        let safeLoss = lossRate.isFinite ? max(0.0, min(1.0, lossRate)) : 1.0
        let lossFactor = max(0.0, 1.0 - 3.0 * safeLoss)

        let safeWeight = speedWeight.isFinite ? max(0.0, min(1.0, speedWeight)) : 0.65
        let composite = 100.0 * (safeWeight * speedNorm + (1.0 - safeWeight) * latencyNorm) * lossFactor
        return max(0.0, min(100.0, composite))
    }

    public static func score(
        entry: PoolEntry,
        speedReferenceMBps: Double,
        config: AppConfig
    ) -> Double {
        score(
            downloadSpeedMBps: entry.downloadSpeedMBps,
            avgLatencyMs: entry.avgLatencyMs,
            lossRate: entry.lossRate,
            speedReferenceMBps: speedReferenceMBps,
            maxLatencyMs: config.maxLatencyMs,
            speedWeight: config.speedWeight
        )
    }

    public static func scoreAll(_ entries: [PoolEntry], config: AppConfig) -> [PoolEntry] {
        guard !entries.isEmpty else { return [] }
        let speedRef = computeSpeedReference(
            entries: entries,
            mode: config.speedReferenceMode,
            manualReferenceMBps: config.manualSpeedReferenceMBps
        )
        return entries.map { entry in
            var updated = entry
            updated.score = score(entry: entry, speedReferenceMBps: speedRef, config: config)
            return updated
        }
    }
}
