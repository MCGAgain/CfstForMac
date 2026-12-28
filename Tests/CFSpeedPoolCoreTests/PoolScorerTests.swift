import Foundation
import Testing
@testable import CFSpeedPoolCore

@Suite("PoolScorer")
struct PoolScorerTests {
    @Test func computesExactCompositeScoreWithWeights() {
        // speedNorm = min(10 / 20, 1) = 0.5
        // latencyNorm = max(0, 1 - 50 / 250) = 0.8
        // lossFactor = 1.0
        // default weight 0.65: 100 * (0.65 * 0.5 + 0.35 * 0.8) = 100 * (0.325 + 0.28) = 60.5
        let balanced = PoolScorer.score(
            downloadSpeedMBps: 10.0,
            avgLatencyMs: 50.0,
            lossRate: 0.0,
            speedReferenceMBps: 20.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.65
        )
        #expect(abs(balanced - 60.5) < 0.0001)

        // Speed-only weight (1.0)
        let speedOnly = PoolScorer.score(
            downloadSpeedMBps: 10.0,
            avgLatencyMs: 200.0,
            lossRate: 0.0,
            speedReferenceMBps: 20.0,
            maxLatencyMs: 250.0,
            speedWeight: 1.0
        )
        #expect(abs(speedOnly - 50.0) < 0.0001)

        // Latency-only weight (0.0)
        let latencyOnly = PoolScorer.score(
            downloadSpeedMBps: 0.0,
            avgLatencyMs: 50.0,
            lossRate: 0.0,
            speedReferenceMBps: 20.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.0
        )
        #expect(abs(latencyOnly - 80.0) < 0.0001)
    }

    @Test func appliesLossPenaltyProperly() {
        // 25% loss -> lossFactor = 1 - 0.5 = 0.5
        let quarterLoss = PoolScorer.score(
            downloadSpeedMBps: 20.0,
            avgLatencyMs: 0.0,
            lossRate: 0.25,
            speedReferenceMBps: 20.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.65
        )
        #expect(abs(quarterLoss - 50.0) < 0.0001)

        // 50% or greater loss -> lossFactor = 0.0
        let halfLoss = PoolScorer.score(
            downloadSpeedMBps: 50.0,
            avgLatencyMs: 10.0,
            lossRate: 0.5,
            speedReferenceMBps: 20.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.65
        )
        #expect(halfLoss == 0.0)
    }

    @Test func adaptiveSpeedReferenceRespectsFloorOf2MBps() {
        // Empty pool -> 2.0 floor
        let emptyRef = PoolScorer.computeSpeedReference(
            entries: [],
            mode: .adaptive,
            manualReferenceMBps: 20.0
        )
        #expect(emptyRef == 2.0)

        // Low-speed pool (P90 < 2.0) -> 2.0 floor
        let slowEntries = [0.4, 0.8, 1.2, 1.5, 1.8].enumerated().map { idx, speed in
            PoolEntry(ip: "104.16.0.\(idx + 1)", avgLatencyMs: 80, downloadSpeedMBps: speed)
        }
        let slowRef = PoolScorer.computeSpeedReference(
            entries: slowEntries,
            mode: .adaptive,
            manualReferenceMBps: 20.0
        )
        #expect(slowRef == 2.0)

        // High-speed pool (P90 > 2.0) -> uses P90
        let fastEntries = [2.0, 5.0, 10.0, 15.0, 20.0, 25.0, 30.0, 35.0, 40.0, 50.0].enumerated().map { idx, speed in
            PoolEntry(ip: "104.16.1.\(idx + 1)", avgLatencyMs: 80, downloadSpeedMBps: speed)
        }
        let fastRef = PoolScorer.computeSpeedReference(
            entries: fastEntries,
            mode: .adaptive,
            manualReferenceMBps: 20.0
        )
        // rank = 0.9 * 9 = 8.1 -> 40.0 + 0.1 * (50.0 - 40.0) = 41.0
        #expect(abs(fastRef - 41.0) < 0.0001)

        // Manual mode ignores P90
        let manualRef = PoolScorer.computeSpeedReference(
            entries: fastEntries,
            mode: .manual,
            manualReferenceMBps: 25.0
        )
        #expect(manualRef == 25.0)
    }

    @Test func guardsAgainstNaNInfinityAndDivisionByZero() {
        let zeroMaxLatency = PoolScorer.score(
            downloadSpeedMBps: 10.0,
            avgLatencyMs: 50.0,
            lossRate: 0.0,
            speedReferenceMBps: 10.0,
            maxLatencyMs: 0.0,
            speedWeight: 0.65
        )
        #expect(zeroMaxLatency.isFinite)
        #expect(abs(zeroMaxLatency - 65.0) < 0.0001)

        let zeroRef = PoolScorer.score(
            downloadSpeedMBps: 2.0,
            avgLatencyMs: 0.0,
            lossRate: 0.0,
            speedReferenceMBps: 0.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.5
        )
        #expect(zeroRef.isFinite)
        #expect(abs(zeroRef - 100.0) < 0.0001)

        let nanInputs = PoolScorer.score(
            downloadSpeedMBps: .nan,
            avgLatencyMs: .nan,
            lossRate: .nan,
            speedReferenceMBps: .nan,
            maxLatencyMs: .nan,
            speedWeight: .nan
        )
        #expect(nanInputs.isFinite)
        #expect(nanInputs == 0.0)

        let infLatency = PoolScorer.score(
            downloadSpeedMBps: .infinity,
            avgLatencyMs: .infinity,
            lossRate: -0.5,
            speedReferenceMBps: 10.0,
            maxLatencyMs: 250.0,
            speedWeight: 0.5
        )
        #expect(infLatency.isFinite)
        #expect(infLatency >= 0.0 && infLatency <= 100.0)
    }
}
