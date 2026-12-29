import Foundation
import Testing
@testable import CFSpeedPoolCore

@Suite("IPPoolStore")
struct IPPoolStoreTests {
    private func makeTempURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolStoreTests-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent("pool.json"))
    }

    @Test func mergesNewEntriesAndUpdatesExistingWithEMA() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IPPoolStore(fileURL: file)
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = t1.addingTimeInterval(300)

        try await store.merge([
            DownloadResult(
                ip: "104.16.1.1",
                port: 443,
                avgLatencyMs: 100.0,
                lossRate: 0.0,
                downloadSpeedMBps: 10.0,
                colo: "HKG",
                testedAt: t1
            )
        ])

        let first = try #require(await store.entry(for: "104.16.1.1"))
        #expect(first.testCount == 1)
        #expect(first.consecutiveFailures == 0)
        #expect(first.avgLatencyMs == 100.0)
        #expect(first.downloadSpeedMBps == 10.0)

        // Simulate one failure, then a successful merge should reset consecutiveFailures to 0
        try await store.recordReverifyFailure(ip: "104.16.1.1", at: t1.addingTimeInterval(60))
        let afterFail = try #require(await store.entry(for: "104.16.1.1"))
        #expect(afterFail.consecutiveFailures == 1)
        #expect(abs(afterFail.downloadSpeedMBps - 7.0) < 0.0001)

        try await store.merge([
            DownloadResult(
                ip: "104.16.1.1",
                port: 443,
                avgLatencyMs: 60.0,
                lossRate: 0.0,
                downloadSpeedMBps: 20.0,
                colo: "HKG",
                testedAt: t2
            )
        ])

        let updated = try #require(await store.entry(for: "104.16.1.1"))
        // EMA latency = 0.65 * 60 + 0.35 * 100 = 39 + 35 = 74
        // EMA speed = 0.65 * 20 + 0.35 * 7 = 13 + 2.45 = 15.45
        #expect(abs(updated.avgLatencyMs - 74.0) < 0.0001)
        #expect(abs(updated.downloadSpeedMBps - 15.45) < 0.0001)
        #expect(updated.lastRawLatencyMs == 60.0)
        #expect(updated.lastRawSpeedMBps == 20.0)
        #expect(updated.testCount == 2)
        #expect(updated.consecutiveFailures == 0)
        #expect(updated.firstSeenAt == t1)
        #expect(updated.lastTestedAt == t2)
    }

    @Test func enforcesCapacityEvictionAndProtectsPinnedEntries() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.poolCapacity = 3
        config.speedReferenceMode = .manual
        config.manualSpeedReferenceMBps = 20.0

        let store = IPPoolStore(fileURL: file, config: config)

        // Insert 3 entries, pin the slowest one
        try await store.merge([
            DownloadResult(ip: "104.16.0.1", avgLatencyMs: 200, downloadSpeedMBps: 1.0, colo: "LAX"),
            DownloadResult(ip: "104.16.0.2", avgLatencyMs: 50, downloadSpeedMBps: 15.0, colo: "HKG"),
            DownloadResult(ip: "104.16.0.3", avgLatencyMs: 60, downloadSpeedMBps: 12.0, colo: "NRT")
        ])
        let pinnedState = try await store.togglePin(ip: "104.16.0.1")
        #expect(pinnedState == true)

        // Merge 2 faster entries -> poolCapacity=3 should keep pinned 0.1 + top 2 unpinned (0.4, 0.5)
        try await store.merge([
            DownloadResult(ip: "104.16.0.4", avgLatencyMs: 30, downloadSpeedMBps: 20.0, colo: "HKG"),
            DownloadResult(ip: "104.16.0.5", avgLatencyMs: 40, downloadSpeedMBps: 18.0, colo: "HKG")
        ])

        let entries = await store.allEntries()
        #expect(entries.count == 3)
        #expect(entries.map(\.ip) == ["104.16.0.4", "104.16.0.5", "104.16.0.1"])
    }

    @Test func keepsAllPinnedEntriesEvenWhenPinnedCountExceedsCapacity() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.poolCapacity = 2
        let store = IPPoolStore(fileURL: file, config: config)

        try await store.merge([
            DownloadResult(ip: "104.16.0.1", avgLatencyMs: 100, downloadSpeedMBps: 5.0),
            DownloadResult(ip: "104.16.0.2", avgLatencyMs: 100, downloadSpeedMBps: 6.0)
        ])
        try await store.setPinned(true, for: "104.16.0.1")
        try await store.setPinned(true, for: "104.16.0.2")

        // Shrink capacity to 1 -> both pinned entries must remain
        config.poolCapacity = 1
        try await store.updateConfig(config)
        #expect(await store.count() == 2)

        // Merging a faster unpinned entry when pinned (2) >= capacity (1) keeps only the 2 pinned entries
        try await store.merge([
            DownloadResult(ip: "104.16.0.3", avgLatencyMs: 10, downloadSpeedMBps: 50.0)
        ])
        let entries = await store.allEntries()
        #expect(entries.count == 2)
        #expect(Set(entries.map(\.ip)) == ["104.16.0.1", "104.16.0.2"])
    }

    @Test func removesUnpinnedAfterThreeConsecutiveFailuresButKeepsPinned() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IPPoolStore(fileURL: file)
        try await store.merge([
            DownloadResult(ip: "104.16.1.1", avgLatencyMs: 50, downloadSpeedMBps: 10.0),
            DownloadResult(ip: "104.16.1.2", avgLatencyMs: 50, downloadSpeedMBps: 10.0)
        ])
        try await store.setPinned(true, for: "104.16.1.2")

        // 1st failure: both remain, speeds scaled by 0.7 -> 7.0
        try await store.recordReverifyFailure(ip: "104.16.1.1")
        try await store.recordReverifyFailure(ip: "104.16.1.2")
        let fail1Unpinned = try #require(await store.entry(for: "104.16.1.1"))
        let fail1Pinned = try #require(await store.entry(for: "104.16.1.2"))
        #expect(abs(fail1Unpinned.downloadSpeedMBps - 7.0) < 0.0001)
        #expect(abs(fail1Pinned.downloadSpeedMBps - 7.0) < 0.0001)

        // 2nd failure: both still remain (eviction threshold is 3), speeds scaled by 0.7 -> 4.9
        try await store.recordReverifyFailure(ip: "104.16.1.1")
        try await store.recordReverifyFailure(ip: "104.16.1.2")
        let fail2Unpinned = try #require(await store.entry(for: "104.16.1.1"))
        let fail2Pinned = try #require(await store.entry(for: "104.16.1.2"))
        #expect(fail2Unpinned.consecutiveFailures == 2)
        #expect(abs(fail2Unpinned.downloadSpeedMBps - 4.9) < 0.0001)
        #expect(fail2Pinned.consecutiveFailures == 2)
        #expect(abs(fail2Pinned.downloadSpeedMBps - 4.9) < 0.0001)

        // 3rd failure: unpinned 1.1 removed, pinned 1.2 kept with speed scaled by 0.7 -> 3.43
        try await store.recordReverifyFailure(ip: "104.16.1.1")
        try await store.recordReverifyFailure(ip: "104.16.1.2")
        #expect(await store.entry(for: "104.16.1.1") == nil)
        let pinned = try #require(await store.entry(for: "104.16.1.2"))
        #expect(pinned.consecutiveFailures == 3)
        #expect(abs(pinned.downloadSpeedMBps - 3.43) < 0.0001)
    }

    @Test func picksStaleEntriesOldestFirstAndSupportsStrictStaleHoursFilter() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.staleHours = 2.0
        config.reverifyBatchSize = 2
        let store = IPPoolStore(fileURL: file, config: config)

        let now = Date(timeIntervalSince1970: 1_700_010_000)
        try await store.merge([
            DownloadResult(ip: "104.16.0.1", avgLatencyMs: 40, downloadSpeedMBps: 10, testedAt: now.addingTimeInterval(-3600 * 5)),
            DownloadResult(ip: "104.16.0.2", avgLatencyMs: 40, downloadSpeedMBps: 10, testedAt: now.addingTimeInterval(-3600 * 3)),
            DownloadResult(ip: "104.16.0.3", avgLatencyMs: 40, downloadSpeedMBps: 10, testedAt: now.addingTimeInterval(-3600 * 1)),
            DownloadResult(ip: "104.16.0.4", avgLatencyMs: 40, downloadSpeedMBps: 10, testedAt: now.addingTimeInterval(-600))
        ])

        let oldestTwo = await store.pickStaleEntries(now: now)
        #expect(oldestTwo.map(\.ip) == ["104.16.0.1", "104.16.0.2"])

        let strictlyStale = await store.pickStaleEntries(batchSize: 10, now: now, onlyOlderThanStaleHours: true)
        #expect(strictlyStale.map(\.ip) == ["104.16.0.1", "104.16.0.2"])
    }

    @Test func persistsAtomicallyAndReloadsCleanly() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = IPPoolStore(fileURL: file)
        // Load on non-existent file succeeds with empty pool
        try await store1.load()
        #expect(await store1.count() == 0)

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try await store1.merge([
            DownloadResult(ip: "104.16.9.1", port: 443, avgLatencyMs: 45, downloadSpeedMBps: 18.5, colo: "HKG", testedAt: timestamp),
            DownloadResult(ip: "104.16.9.2", port: 8443, avgLatencyMs: 70, downloadSpeedMBps: 12.0, colo: "NRT", testedAt: timestamp)
        ])
        try await store1.setPinned(true, for: "104.16.9.2")

        // Reload into a brand-new actor instance
        let store2 = IPPoolStore(fileURL: file)
        try await store2.load()
        let loaded = await store2.allEntries()
        #expect(loaded.count == 2)
        #expect(loaded[0].ip == "104.16.9.1")
        #expect(loaded[1].ip == "104.16.9.2")
        #expect(loaded[1].isPinned == true)
        #expect(loaded[1].port == 8443)

        // Verify no stray temp files
        let dirContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(dirContents == ["pool.json"])
    }

    @Test func exportsCSVTXTAndJSON() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IPPoolStore(fileURL: file)
        #expect(await store.exportTXT() == "")

        let t = Date(timeIntervalSince1970: 1_700_000_000)
        try await store.merge([
            DownloadResult(ip: "104.16.2.1", port: 443, avgLatencyMs: 30, downloadSpeedMBps: 25.0, colo: "HKG", testedAt: t),
            DownloadResult(ip: "104.16.2.2", port: 443, avgLatencyMs: 60, downloadSpeedMBps: 10.0, colo: "SJC", testedAt: t)
        ])

        let csv = await store.exportCSV()
        let csvLines = csv.split(separator: "\n")
        #expect(csvLines.count == 3)
        #expect(csvLines[0].hasPrefix("IP,Port,Score,"))
        #expect(csvLines[1].hasPrefix("104.16.2.1,443,"))
        #expect(csvLines[2].hasPrefix("104.16.2.2,443,"))

        let txtTop1 = await store.exportTXT(top: 1)
        #expect(txtTop1 == "104.16.2.1\n")

        let txtWithPort = await store.exportTXT(includePort: true)
        #expect(txtWithPort == "104.16.2.1:443\n104.16.2.2:443\n")

        let jsonData = try await store.exportJSON(top: 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([PoolEntry].self, from: jsonData)
        #expect(decoded.count == 1)
        #expect(decoded[0].ip == "104.16.2.1")
    }
}
