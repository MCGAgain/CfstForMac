import Foundation
import Network
import Testing
@testable import CFSpeedPoolCore

@Suite("IPPoolStore Peer Merge")
struct IPPoolStorePeerMergeTests {
    private func makeTempURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolPeerMergeTests-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent("pool.json"))
    }

    @Test("Adds new remote entries without stealing isPinned, EMA-merges newer, skips older/equal, and is strictly idempotent")
    func mergeFromPeerSemanticsAndIdempotency() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.poolCapacity = 10
        config.speedReferenceMode = .manual
        config.manualSpeedReferenceMBps = 20.0
        let store = IPPoolStore(fileURL: file, config: config)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(600)
        let t2 = t0.addingTimeInterval(1200)

        // Seed local pool with 2 entries:
        // - 104.16.1.1 (pinned, tested at t1, failed once)
        // - 104.16.1.2 (unpinned, tested at t2)
        try await store.merge([
            DownloadResult(ip: "104.16.1.1", port: 443, avgLatencyMs: 100.0, lossRate: 0.0, downloadSpeedMBps: 10.0, colo: "HKG", testedAt: t1),
            DownloadResult(ip: "104.16.1.2", port: 443, avgLatencyMs: 50.0, lossRate: 0.0, downloadSpeedMBps: 15.0, colo: "NRT", testedAt: t2)
        ], persist: false)
        try await store.setPinned(true, for: "104.16.1.1", persist: false)
        try await store.recordReverifyFailure(ip: "104.16.1.1", at: t1.addingTimeInterval(30), persist: false)
        // After failure: 104.16.1.1 has downloadSpeedMBps = 7.0, consecutiveFailures = 1, lastTestedAt = t1+30

        let remoteEntries: [PoolEntry] = [
            // Newer than local 104.16.1.1 (t2 > t1+30) -> EMA merge, preserve local isPinned=true, reset consecutiveFailures=0
            PoolEntry(
                ip: "104.16.1.1",
                port: 443,
                colo: "SIN",
                avgLatencyMs: 60.0,
                downloadSpeedMBps: 20.0,
                lossRate: 0.05,
                lastRawLatencyMs: 58.0,
                lastRawSpeedMBps: 21.0,
                testCount: 4,
                firstSeenAt: t0,
                lastTestedAt: t2,
                isPinned: false
            ),
            // Older than local 104.16.1.2 (t1 < t2) -> skipped
            PoolEntry(
                ip: "104.16.1.2",
                port: 443,
                colo: "LAX",
                avgLatencyMs: 200.0,
                downloadSpeedMBps: 1.0,
                lossRate: 0.2,
                testCount: 9,
                firstSeenAt: t0,
                lastTestedAt: t1,
                isPinned: true
            ),
            // Brand-new IP with remote isPinned=true -> added with isPinned=false
            PoolEntry(
                ip: "104.16.1.3",
                port: 8443,
                colo: "HKG",
                avgLatencyMs: 42.0,
                downloadSpeedMBps: 18.5,
                lossRate: 0.0,
                lastRawLatencyMs: 41.0,
                lastRawSpeedMBps: 19.0,
                testCount: 3,
                firstSeenAt: t0,
                lastTestedAt: t2,
                isPinned: true
            )
        ]

        let summary1 = try await store.mergeFromPeer(remoteEntries, persist: true)
        #expect(summary1 == PeerMergeSummary(
            receivedCount: 3,
            addedCount: 1,
            updatedCount: 1,
            skippedOlderCount: 1,
            evictedCount: 0,
            finalCount: 3
        ))

        let merged1 = try #require(await store.entry(for: "104.16.1.1"))
        // EMA latency = 0.65 * 60 + 0.35 * 100 = 74.0
        // EMA speed = 0.65 * 20 + 0.35 * 7 = 15.45
        #expect(abs(merged1.avgLatencyMs - 74.0) < 0.0001)
        #expect(abs(merged1.downloadSpeedMBps - 15.45) < 0.0001)
        #expect(merged1.lossRate == 0.05)
        #expect(merged1.lastRawLatencyMs == 58.0)
        #expect(merged1.lastRawSpeedMBps == 21.0)
        #expect(merged1.colo == "SIN")
        #expect(merged1.testCount == 5) // max(1, 4) + 1
        #expect(merged1.consecutiveFailures == 0)
        #expect(merged1.isPinned == true) // preserved local pin
        #expect(merged1.lastTestedAt == t2)

        let untouched2 = try #require(await store.entry(for: "104.16.1.2"))
        #expect(untouched2.avgLatencyMs == 50.0)
        #expect(untouched2.downloadSpeedMBps == 15.0)
        #expect(untouched2.colo == "NRT")
        #expect(untouched2.isPinned == false)

        let added3 = try #require(await store.entry(for: "104.16.1.3"))
        #expect(added3.isPinned == false) // never steals local pin slot
        #expect(added3.port == 8443)
        #expect(added3.colo == "HKG")
        #expect(added3.downloadSpeedMBps == 18.5)
        #expect(added3.avgLatencyMs == 42.0)
        #expect(added3.lastRawLatencyMs == 41.0)
        #expect(added3.lastRawSpeedMBps == 19.0)
        #expect(added3.testCount == 3)
        #expect(added3.firstSeenAt == t0)
        #expect(added3.lastTestedAt == t2)

        // Second merge with identical remoteEntries must be strictly idempotent (zero drift)
        let snapshotBeforeRepeat = await store.allEntries()
        let summary2 = try await store.mergeFromPeer(remoteEntries, persist: true)
        #expect(summary2 == PeerMergeSummary(
            receivedCount: 3,
            addedCount: 0,
            updatedCount: 0,
            skippedOlderCount: 3,
            evictedCount: 0,
            finalCount: 3
        ))
        let snapshotAfterRepeat = await store.allEntries()
        #expect(snapshotAfterRepeat == snapshotBeforeRepeat)
    }

    @Test("Evicts lowest-scoring unpinned entries on capacity overflow while protecting local pinned entries")
    func mergeFromPeerEnforcesCapacityAndCountsEvictions() async throws {
        let (dir, file) = makeTempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.poolCapacity = 3
        config.speedReferenceMode = .manual
        config.manualSpeedReferenceMBps = 20.0
        let store = IPPoolStore(fileURL: file, config: config)

        let t = Date(timeIntervalSince1970: 1_700_000_000)
        try await store.merge([
            DownloadResult(ip: "104.16.0.1", avgLatencyMs: 250, downloadSpeedMBps: 1.0, colo: "LAX", testedAt: t),
            DownloadResult(ip: "104.16.0.2", avgLatencyMs: 120, downloadSpeedMBps: 6.0, colo: "NRT", testedAt: t),
            DownloadResult(ip: "104.16.0.3", avgLatencyMs: 90, downloadSpeedMBps: 9.0, colo: "HKG", testedAt: t)
        ], persist: false)
        try await store.setPinned(true, for: "104.16.0.1", persist: false)

        let remoteFast: [PoolEntry] = [
            PoolEntry(ip: "104.16.0.4", colo: "HKG", avgLatencyMs: 30, downloadSpeedMBps: 20.0, firstSeenAt: t, lastTestedAt: t, isPinned: true),
            PoolEntry(ip: "104.16.0.5", colo: "HKG", avgLatencyMs: 40, downloadSpeedMBps: 18.0, firstSeenAt: t, lastTestedAt: t, isPinned: false)
        ]

        let summary = try await store.mergeFromPeer(remoteFast, persist: false)
        #expect(summary.receivedCount == 2)
        #expect(summary.addedCount == 2)
        #expect(summary.updatedCount == 0)
        #expect(summary.skippedOlderCount == 0)
        #expect(summary.evictedCount == 2)
        #expect(summary.finalCount == 3)

        let kept = await store.allEntries()
        #expect(kept.map(\.ip) == ["104.16.0.4", "104.16.0.5", "104.16.0.1"])
        #expect(kept.first(where: { $0.ip == "104.16.0.1" })?.isPinned == true)
        #expect(kept.first(where: { $0.ip == "104.16.0.4" })?.isPinned == false)
    }
}

@Suite("LANPoolSyncService")
struct LANPoolSyncServiceTests {
    @Test("Normalizes peer endpoints across host:port, URLs, paths, and default port")
    func normalizePeerEndpoints() {
        let p1 = LANPoolSyncService.normalizePeerEndpoint("192.168.88.10:18080")
        #expect(p1?.host == "192.168.88.10")
        #expect(p1?.port == 18080)

        let p2 = LANPoolSyncService.normalizePeerEndpoint("http://192.168.88.10:18081")
        #expect(p2?.host == "192.168.88.10")
        #expect(p2?.port == 18081)

        let p3 = LANPoolSyncService.normalizePeerEndpoint("http://192.168.88.10:18082/pool.json")
        #expect(p3?.host == "192.168.88.10")
        #expect(p3?.port == 18082)

        let p4 = LANPoolSyncService.normalizePeerEndpoint("  192.168.88.10  ")
        #expect(p4?.host == "192.168.88.10")
        #expect(p4?.port == 18080)

        let p5 = LANPoolSyncService.normalizePeerEndpoint("mac-studio.local:9000/pool.json")
        #expect(p5?.host == "mac-studio.local")
        #expect(p5?.port == 9000)

        #expect(LANPoolSyncService.normalizePeerEndpoint("") == nil)
        #expect(LANPoolSyncService.normalizePeerEndpoint("   ") == nil)
        #expect(LANPoolSyncService.normalizePeerEndpoint("ftp://192.168.88.10:18080") == nil)
        #expect(LANPoolSyncService.normalizePeerEndpoint("192.168.88.10:70000") == nil)
        #expect(LANPoolSyncService.normalizePeerEndpoint("bad host:18080") == nil)
    }

    @Test("End-to-end live LANShareServer -> LANPoolSyncService.fetchPool & syncAll -> IPPoolStore.mergeFromPeer")
    func endToEndLivePeerSyncAndMerge() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolLiveSync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let resolved = try #require(await InterfaceDetector.resolveNWInterface())

        // Remote peer pool
        var remoteConfig = AppConfig()
        remoteConfig.poolCapacity = 10
        remoteConfig.speedReferenceMode = .manual
        remoteConfig.manualSpeedReferenceMBps = 20.0
        let remoteStore = IPPoolStore(fileURL: tempDir.appendingPathComponent("remote_pool.json"), config: remoteConfig)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = t1.addingTimeInterval(600)
        try await remoteStore.merge([
            DownloadResult(ip: "104.16.50.1", port: 443, avgLatencyMs: 35.0, lossRate: 0.0, downloadSpeedMBps: 22.0, colo: "HKG", testedAt: t2),
            DownloadResult(ip: "104.16.50.2", port: 443, avgLatencyMs: 45.0, lossRate: 0.0, downloadSpeedMBps: 19.0, colo: "NRT", testedAt: t2)
        ], persist: false)
        try await remoteStore.setPinned(true, for: "104.16.50.1", persist: false)

        let server = LANShareServer(poolStore: remoteStore)
        let port = try await server.start(port: 0)
        defer {
            Task { await server.stop() }
        }

        let syncService = LANPoolSyncService()

        // 1. Direct fetchPool via loopback
        let loopbackEntries = try await syncService.fetchPool(
            from: "http://127.0.0.1:\(port)/pool.json",
            interface: resolved.interface,
            timeoutMs: 3000
        )
        #expect(loopbackEntries.count == 2)
        #expect(Set(loopbackEntries.map(\.ip)) == ["104.16.50.1", "104.16.50.2"])

        // 2. Direct fetchPool via real physical LAN IPv4 (strictly bound to physical NIC)
        let lanEntries = try await syncService.fetchPool(
            from: "\(resolved.info.ipv4Address):\(port)",
            interface: resolved.interface,
            timeoutMs: 3000
        )
        #expect(lanEntries.count == 2)

        // 3. Full syncAll into a local pool with capacity 3 and 1 slow pinned entry + 1 offline peer
        var localConfig = AppConfig()
        localConfig.poolCapacity = 3
        localConfig.speedReferenceMode = .manual
        localConfig.manualSpeedReferenceMBps = 20.0
        let localStore = IPPoolStore(fileURL: tempDir.appendingPathComponent("local_pool.json"), config: localConfig)

        try await localStore.merge([
            DownloadResult(ip: "104.16.50.9", port: 443, avgLatencyMs: 220.0, lossRate: 0.0, downloadSpeedMBps: 2.0, colo: "LAX", testedAt: t1),
            DownloadResult(ip: "104.16.50.8", port: 443, avgLatencyMs: 150.0, lossRate: 0.0, downloadSpeedMBps: 5.0, colo: "SJC", testedAt: t1)
        ], persist: false)
        try await localStore.setPinned(true, for: "104.16.50.9", persist: false)

        let batch = await syncService.syncAll(
            peers: ["\(resolved.info.ipv4Address):\(port)", "127.0.0.1:1"],
            poolStore: localStore,
            preferredInterfaceName: resolved.info.name,
            timeoutMs: 1500
        )

        #expect(batch.results.count == 2)
        #expect(batch.succeededCount == 1)
        #expect(batch.failedCount == 1)
        #expect(batch.totalSummary.receivedCount == 2)
        #expect(batch.totalSummary.addedCount == 2)
        #expect(batch.totalSummary.evictedCount == 1)
        #expect(batch.totalSummary.finalCount == 3)

        let mergedEntries = await localStore.allEntries()
        #expect(mergedEntries.map(\.ip) == ["104.16.50.1", "104.16.50.2", "104.16.50.9"])
        #expect(mergedEntries.first(where: { $0.ip == "104.16.50.9" })?.isPinned == true)
        #expect(mergedEntries.first(where: { $0.ip == "104.16.50.1" })?.isPinned == false)

        // 4. Repeat syncAll -> strictly idempotent
        let repeatBatch = await syncService.syncAll(
            peers: ["\(resolved.info.ipv4Address):\(port)"],
            poolStore: localStore,
            preferredInterfaceName: resolved.info.name,
            timeoutMs: 3000
        )
        #expect(repeatBatch.succeededCount == 1)
        #expect(repeatBatch.totalSummary.addedCount == 0)
        #expect(repeatBatch.totalSummary.updatedCount == 0)
        #expect(repeatBatch.totalSummary.skippedOlderCount == 2)
        #expect(repeatBatch.totalSummary.evictedCount == 0)
        #expect(repeatBatch.totalSummary.finalCount == 3)
    }
}
