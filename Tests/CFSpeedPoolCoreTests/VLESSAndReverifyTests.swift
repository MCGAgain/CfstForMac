import Foundation
import Network
import Testing
@testable import CFSpeedPoolCore

@Suite("VLESSConfig Parsing & Xray JSON Generation")
struct VLESSConfigTests {
    @Test("Parses VLESS + WS + TLS share URI and hides UUID in summary")
    func parseWebSocketTLS() throws {
        let uuid = "11111111-2222-3333-4444-555555555555"
        let uri = "vless://\(uuid)@example.top:443?type=ws&security=tls&path=%2Fvlessws&host=node.example.top&sni=node.example.top&fp=chrome&alpn=http%2F1.1&encryption=none#My%20LA%20Node"

        let cfg = try VLESSConfig.parse(uri)
        #expect(cfg.uuid == uuid)
        #expect(cfg.address == "example.top")
        #expect(cfg.port == 443)
        #expect(cfg.network == "ws")
        #expect(cfg.security == "tls")
        #expect(cfg.path == "/vlessws")
        #expect(cfg.host == "node.example.top")
        #expect(cfg.sni == "node.example.top")
        #expect(cfg.fingerprint == "chrome")
        #expect(cfg.alpn == ["http/1.1"])
        #expect(cfg.allowInsecure == false)
        #expect(cfg.remark == "My LA Node")

        // Sanitized summary must never expose UUID
        #expect(!cfg.sanitizedSummary.contains(uuid))
        #expect(cfg.sanitizedSummary.contains("WS + TLS"))
        #expect(cfg.sanitizedSummary.contains("node.example.top"))
        #expect(cfg.sanitizedSummary.contains("/vlessws"))

        let jsonData = try cfg.buildXrayConfigJSON(localHTTPPort: 19001, relayPort: 19002)
        let obj = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let inbounds = try #require(obj["inbounds"] as? [[String: Any]])
        #expect(inbounds.first?["port"] as? Int == 19001)
        #expect(inbounds.first?["protocol"] as? String == "http")

        let outbounds = try #require(obj["outbounds"] as? [[String: Any]])
        let settings = try #require(outbounds.first?["settings"] as? [String: Any])
        let vnext = try #require(settings["vnext"] as? [[String: Any]])
        #expect(vnext.first?["address"] as? String == "127.0.0.1")
        #expect(vnext.first?["port"] as? Int == 19002)
    }

    @Test("Parses VLESS + gRPC + TLS and XHTTP URIs accurately")
    func parseGRPCAndXHTTP() throws {
        let grpcURI = "vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@edge.example.com:2083?type=grpc&security=tls&serviceName=grpc-svc&mode=multi&sni=edge.example.com&alpn=h2"
        let grpc = try VLESSConfig.parse(grpcURI)
        #expect(grpc.network == "grpc")
        #expect(grpc.port == 2083)
        #expect(grpc.serviceName == "grpc-svc")
        #expect(grpc.mode == "multi")
        #expect(grpc.alpn == ["h2"])

        let xhttpURI = "vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@edge.example.com:443?type=xhttp&security=tls&path=%2Fxh&mode=auto"
        let xhttp = try VLESSConfig.parse(xhttpURI)
        #expect(xhttp.network == "xhttp")
        #expect(xhttp.path == "/xh")
        #expect(xhttp.sni == "edge.example.com")
        #expect(xhttp.host == "edge.example.com")
        #expect(xhttp.mode == "auto")
    }

    @Test("Rejects empty, malformed, non-VLESS, and Reality URIs with clear errors")
    func parseErrors() {
        #expect(throws: VLESSParseError.emptyURI) {
            try VLESSConfig.parse("   ")
        }
        #expect(throws: VLESSParseError.invalidScheme("vmess")) {
            try VLESSConfig.parse("vmess://abc@example.com:443")
        }
        #expect(throws: VLESSParseError.missingUUID) {
            try VLESSConfig.parse("vless://example.com:443?type=ws&security=tls")
        }
        #expect(throws: VLESSParseError.unsupportedSecurity("reality")) {
            try VLESSConfig.parse("vless://11111111-2222-3333-4444-555555555555@example.com:443?type=tcp&security=reality")
        }
        #expect(throws: VLESSParseError.unsupportedNetwork("kcp")) {
            try VLESSConfig.parse("vless://11111111-2222-3333-4444-555555555555@example.com:443?type=kcp&security=tls")
        }
    }

    @Test("Generated Xray JSON passes `xray run -test -c stdin:` when local xray binary is installed")
    func generatedJSONValidatedByLocalXray() throws {
        guard let info = XrayProxyTester.resolveXrayBinary() else { return }

        let wsCfg = try VLESSConfig.parse(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443?type=ws&security=tls&path=%2Fvlessws&host=example.com&sni=example.com&fp=chrome&alpn=http%2F1.1"
        )
        let data = try wsCfg.buildXrayConfigJSON(localHTTPPort: 19111, relayPort: 19112)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: info.path)
        proc.arguments = ["run", "-test", "-c", "stdin:"]
        let stdinPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()

        try proc.run()
        stdinPipe.fileHandleForWriting.write(data)
        try? stdinPipe.fileHandleForWriting.close()
        proc.waitUntilExit()

        #expect(proc.terminationStatus == 0)
    }
}

@Suite("PhysicalInterfaceTCPRelay Loopback Forwarding")
struct PhysicalInterfaceTCPRelayTests {
    @Test("Forwards TCP traffic cleanly to local HTTP server and stops cleanly")
    func forwardsHTTPThroughRelay() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolRelayTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = IPPoolStore(fileURL: tempDir.appendingPathComponent("pool.json"))
        try await store.merge([
            DownloadResult(ip: "104.26.14.67", port: 443, avgLatencyMs: 380.0, lossRate: 0.0, downloadSpeedMBps: 15.5, colo: "SEA")
        ], persist: false)

        let server = LANShareServer(poolStore: store)
        let upstreamPort = try await server.start(port: 0)
        defer {
            Task { await server.stop() }
        }

        let relay = try PhysicalInterfaceTCPRelay(
            targetIP: "127.0.0.1",
            targetPort: Int(upstreamPort),
            interface: nil,
            connectTimeoutSeconds: 5
        )
        let relayPort = try await relay.start()
        defer { relay.stop() }

        #expect(relayPort > 0)
        #expect(relay.listeningPort == relayPort)

        let client = BoundNetworkClient()
        let resp = try await client.httpGetPlainText(
            host: "127.0.0.1",
            port: relayPort,
            path: "/best.txt",
            timeoutMs: 4000,
            interface: nil
        )
        #expect(resp.header.statusCode == 200)
        #expect(resp.body.trimmingCharacters(in: .whitespacesAndNewlines) == "104.26.14.67")

        relay.stop()
        #expect(relay.listeningPort == 0)
    }
}

@Suite("Full-Pool Batched Reverify & Prerequisites")
struct FullPoolBatchedReverifyTests {
    @Test("Splits 25 pool entries into [10, 10, 5] batches and drains all stale entries across batches")
    func multiBatchStaleReverifyDrain() async throws {
        let batches = LoopScheduler.splitIntoReverifyBatches(Array(1...25), batchSize: 10)
        #expect(batches.count == 3)
        #expect(batches[0].count == 10)
        #expect(batches[1].count == 10)
        #expect(batches[2].count == 5)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolBatchReverify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = AppConfig()
        config.reverifyEveryNRounds = 3
        config.staleHours = 2.0
        config.reverifyBatchSize = 10

        let store = IPPoolStore(fileURL: tempDir.appendingPathComponent("pool.json"), config: config)
        let scheduler = LoopScheduler(poolStore: store, config: config)
        let now = Date(timeIntervalSince1970: 1_700_050_000)

        // Seed 25 stale IPs (3 hours old, staggered by 10s so oldest-first order is deterministic)
        let seed: [DownloadResult] = (1...25).map { idx in
            DownloadResult(
                ip: "104.26.1.\(idx)",
                port: 443,
                avgLatencyMs: 390.0,
                lossRate: 0.0,
                downloadSpeedMBps: 5.0,
                colo: "SEA",
                testedAt: now.addingTimeInterval(-3600 * 3 - Double(26 - idx) * 10)
            )
        }
        try await store.merge(seed, persist: false)

        let allOldestFirst = await store.allEntriesOldestFirst(now: now, onlyOlderThanStaleHours: true)
        #expect(allOldestFirst.count == 25)
        #expect(allOldestFirst.first?.ip == "104.26.1.1")
        #expect(allOldestFirst.last?.ip == "104.26.1.25")

        // Batch 1 (10 IPs refreshed to `now`): 15 stale remain -> shouldTriggerReverify MUST stay true
        let batch1 = Array(allOldestFirst.prefix(10))
        try await store.merge(batch1.map {
            DownloadResult(ip: $0.ip, port: 443, avgLatencyMs: 380, downloadSpeedMBps: 6.0, colo: "SEA", testedAt: now)
        }, persist: false)
        #expect(await store.allEntriesOldestFirst(now: now, onlyOlderThanStaleHours: true).count == 15)
        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == true)

        // Batch 2 (next 10 IPs refreshed): 5 stale remain -> shouldTriggerReverify MUST stay true
        let batch2 = await store.pickStaleEntries(batchSize: 10, now: now, onlyOlderThanStaleHours: true)
        #expect(batch2.count == 10)
        #expect(batch2.first?.ip == "104.26.1.11")
        try await store.merge(batch2.map {
            DownloadResult(ip: $0.ip, port: 443, avgLatencyMs: 380, downloadSpeedMBps: 6.0, colo: "SEA", testedAt: now)
        }, persist: false)
        #expect(await store.allEntriesOldestFirst(now: now, onlyOlderThanStaleHours: true).count == 5)
        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == true)

        // Batch 3 (final 5 IPs refreshed): 0 stale remain -> shouldTriggerReverify becomes false
        let batch3 = await store.pickStaleEntries(batchSize: 10, now: now, onlyOlderThanStaleHours: true)
        #expect(batch3.count == 5)
        #expect(batch3.first?.ip == "104.26.1.21")
        try await store.merge(batch3.map {
            DownloadResult(ip: $0.ip, port: 443, avgLatencyMs: 380, downloadSpeedMBps: 6.0, colo: "SEA", testedAt: now)
        }, persist: false)
        #expect(await store.allEntriesOldestFirst(now: now, onlyOlderThanStaleHours: true).isEmpty)
        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == false)

        // Lookup by IP list filters deleted entries cleanly
        try await store.remove(ip: "104.26.1.2", persist: false)
        let lookedUp = await store.entries(forIPs: ["104.26.1.1", "104.26.1.2", "104.26.1.3"])
        #expect(lookedUp.map(\.ip) == ["104.26.1.1", "104.26.1.3"])
    }

    @Test("LoopScheduler validates VLESS prerequisites before starting")
    func validatesVLESSPrerequisites() {
        var config = AppConfig()
        config.benchmarkMode = .vlessProxy
        config.vlessShareURI = ""
        #expect(LoopScheduler.validatePrerequisites(for: config) != nil)

        config.vlessShareURI = "vless://11111111-2222-3333-4444-555555555555@example.com:443?type=ws&security=tls&path=%2Fws&sni=example.com"
        config.xrayBinaryPath = "/nonexistent/path/to/xray"
        #expect(LoopScheduler.validatePrerequisites(for: config) != nil)

        if XrayProxyTester.resolveXrayBinary() != nil {
            config.xrayBinaryPath = ""
            #expect(LoopScheduler.validatePrerequisites(for: config) == nil)
        }
    }

    @Test("AppConfig v4 preserves VLESS proxy settings across JSON round-trip")
    func v4ConfigRoundTrip() throws {
        var config = AppConfig()
        config.benchmarkMode = .vlessProxy
        config.vlessShareURI = "vless://11111111-2222-3333-4444-555555555555@example.com:443?type=ws&security=tls"
        config.proxyDelayURL = "https://www.google.com/generate_204"
        config.proxyDownloadURL = "https://cachefly.cachefly.net/50mb.test"
        config.proxyDownloadDurationSec = 6.0
        config.proxyDownloadMaxMB = 20.0
        config.maxAutoRounds = 5

        let encoded = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(decoded == config)
        #expect(decoded.configVersion == 4)
    }
}
