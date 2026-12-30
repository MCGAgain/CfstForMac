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

    @Test("Parses VLESS URIs with unencoded spaces, brackets, CJK, and emoji in #remark")
    func parseUnencodedRemark() throws {
        let uri = "vless://11111111-2222-3333-4444-555555555555@example.com:443?type=ws&security=tls&path=%2Fws&sni=example.com#🇺🇸 美国洛杉矶 [CF] 01"
        let cfg = try VLESSConfig.parse(uri)
        #expect(cfg.remark == "🇺🇸 美国洛杉矶 [CF] 01")
        #expect(cfg.sni == "example.com")
        #expect(cfg.path == "/ws")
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

    @Test("Preserves reverse traffic when client half-closes TCP write side")
    func preservesResponseAfterClientHalfClose() async throws {
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.allowLocalEndpointReuse = true
        params.preferNoProxies = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let serverListener = try NWListener(using: params)
        let serverQueue = DispatchQueue(label: "CFSpeedPool.HalfCloseTestServer")

        let serverPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            final class Box: @unchecked Sendable {
                var resumed = false
            }
            let box = Box()
            serverListener.stateUpdateHandler = { state in
                if case .ready = state, !box.resumed, let p = serverListener.port?.rawValue {
                    box.resumed = true
                    cont.resume(returning: p)
                } else if case .failed(let err) = state, !box.resumed {
                    box.resumed = true
                    cont.resume(throwing: err)
                }
            }
            serverListener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                // Read until client sends EOF (half-close), then reply with payload + FIN
                @Sendable func readUntilEOF() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, _ in
                        if isComplete {
                            let reply = Data("HALF_CLOSE_OK".utf8)
                            serverQueue.asyncAfter(deadline: .now() + 0.05) {
                                conn.send(
                                    content: reply,
                                    contentContext: .finalMessage,
                                    isComplete: true,
                                    completion: .contentProcessed { _ in }
                                )
                            }
                        } else {
                            readUntilEOF()
                        }
                    }
                }
                readUntilEOF()
            }
            serverListener.start(queue: serverQueue)
        }
        defer { serverListener.cancel() }

        let relay = try PhysicalInterfaceTCPRelay(
            targetIP: "127.0.0.1",
            targetPort: Int(serverPort),
            interface: nil,
            connectTimeoutSeconds: 5
        )
        let relayPort = try await relay.start()
        defer { relay.stop() }

        let clientParams = NWParameters.tcp
        clientParams.preferNoProxies = true
        clientParams.prohibitedInterfaceTypes = [.other]
        let clientConn = NWConnection(
            to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: relayPort)!),
            using: clientParams
        )
        let clientQueue = DispatchQueue(label: "CFSpeedPool.HalfCloseTestClient")

        let received: Data = try await withCheckedThrowingContinuation { cont in
            final class Box: @unchecked Sendable {
                var resumed = false
                var acc = Data()
            }
            let box = Box()

            @Sendable func receiveAll() {
                clientConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                    if let data { box.acc.append(data) }
                    if isComplete || error != nil {
                        if !box.resumed {
                            box.resumed = true
                            cont.resume(returning: box.acc)
                        }
                    } else {
                        receiveAll()
                    }
                }
            }

            clientConn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // Send request and immediately half-close client write side
                    clientConn.send(
                        content: Data("PING".utf8),
                        contentContext: .finalMessage,
                        isComplete: true,
                        completion: .contentProcessed { _ in
                            receiveAll()
                        }
                    )
                case .failed(let err):
                    if !box.resumed {
                        box.resumed = true
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            clientConn.start(queue: clientQueue)
        }
        clientConn.cancel()

        #expect(String(data: received, encoding: .utf8) == "HALF_CLOSE_OK")
    }
}

@Suite("XrayProxyTester Cancellation, Caps & Failure Safety")
struct XrayProxyTesterSafetyTests {
    @Test("Pre-cancelled measureProxyDownload returns XrayProxyError.cancelled immediately without hanging")
    func preCancelledDownloadDoesNotHang() async {
        let tester = XrayProxyTester()
        let url = URL(string: "http://127.0.0.1:1/never")!

        let task = Task {
            try await tester.measureProxyDownload(
                url: url,
                proxyPort: nil,
                maxDurationSec: 5.0,
                maxBytes: 1_048_576
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected cancellation error")
        } catch let err as XrayProxyError {
            #expect(err.description == XrayProxyError.cancelled.description)
        } catch is CancellationError {
            // Also acceptable
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("measureProxyDownload stops immediately upon hitting maxBytes cap")
    func downloadStopsAtByteCap() async throws {
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let serverQueue = DispatchQueue(label: "CFSpeedPool.ByteCapTestServer")

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            final class Box: @unchecked Sendable { var done = false }
            let box = Box()
            listener.stateUpdateHandler = { state in
                if case .ready = state, !box.done, let p = listener.port?.rawValue {
                    box.done = true
                    cont.resume(returning: p)
                } else if case .failed(let err) = state, !box.done {
                    box.done = true
                    cont.resume(throwing: err)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    let totalLen = 20 * 1_048_576 // 20 MB advertised
                    let header = Data("HTTP/1.1 200 OK\r\nContent-Length: \(totalLen)\r\nConnection: close\r\n\r\n".utf8)
                    let chunk = Data(repeating: 0x41, count: 65_536)
                    conn.send(content: header, completion: .contentProcessed { _ in
                        @Sendable func sendLoop(_ remaining: Int) {
                            guard remaining > 0 else { return }
                            conn.send(content: chunk, completion: .contentProcessed { err in
                                if err == nil {
                                    sendLoop(remaining - chunk.count)
                                }
                            })
                        }
                        sendLoop(totalLen)
                    })
                }
            }
            listener.start(queue: serverQueue)
        }
        defer { listener.cancel() }

        let tester = XrayProxyTester()
        let url = URL(string: "http://127.0.0.1:\(port)/20mb.bin")!
        let capBytes: Int64 = 512 * 1024 // 512 KB cap
        let result = try await tester.measureProxyDownload(
            url: url,
            proxyPort: nil,
            maxDurationSec: 5.0,
            maxBytes: capBytes
        )

        #expect(result.bytesReceived >= capBytes)
        // Must have stopped well short of the full 20 MB payload
        #expect(result.bytesReceived < 4 * 1_048_576)
        #expect(result.speedMBps > 0)
    }

    @Test("benchmarkCandidateIP throws catchable Swift error instead of crashing when binary exits immediately")
    func brokenBinaryThrowsInsteadOfCrashing() async throws {
        let tester = XrayProxyTester()
        let vless = try VLESSConfig.parse("vless://11111111-2222-3333-4444-555555555555@example.com:443?type=ws&security=tls")

        do {
            _ = try await tester.benchmarkCandidateIP(
                ip: "127.0.0.1",
                port: 443,
                vlessConfig: vless,
                xrayBinaryPath: "/usr/bin/false",
                delayURL: URL(string: "http://www.gstatic.com/generate_204")!,
                downloadURL: URL(string: "http://127.0.0.1:1/test")!,
                maxDownloadDurationSec: 2.0,
                maxDownloadMB: 1.0,
                delayTimeoutSec: 2.0,
                interface: nil
            )
            Issue.record("Expected XrayProxyError when binary exits immediately")
        } catch is XrayProxyError {
            // Expected clean Swift error (no Obj-C NSException crash on broken pipe)
        }
    }
}

@Suite("Full-Pool Batched Reverify & Prerequisites")
struct FullPoolBatchedReverifyTests {
    @Test("LoopScheduler auto-reverify queue drains 25 stale entries in [10, 10, 5] batches even when staleHours == 0")
    func multiBatchStaleReverifyDrain() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolBatchReverify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = AppConfig()
        config.reverifyEveryNRounds = 3
        config.staleHours = 0.0 // Regression test: staleHours == 0 must not infinite-loop!
        config.reverifyBatchSize = 10

        let store = IPPoolStore(fileURL: tempDir.appendingPathComponent("pool.json"), config: config)
        let scheduler = LoopScheduler(poolStore: store, config: config)
        let now = Date(timeIntervalSince1970: 1_700_050_000)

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

        // Batch 1: 10 entries, 15 remaining in snapshot queue
        let b1 = await scheduler.popNextAutoReverifyBatch(now: now)
        #expect(b1.count == 10)
        #expect(b1.first?.ip == "104.26.1.1")
        #expect(await scheduler.autoReverifyQueueRemainingCount() == 15)

        // Remove one queued IP before batch 2 to ensure deleted entries are skipped cleanly
        try await store.remove(ip: "104.26.1.12", persist: false)

        // Batch 2: 9 entries (10 popped, 1 deleted), 5 remaining
        let b2 = await scheduler.popNextAutoReverifyBatch(now: now)
        #expect(b2.count == 9)
        #expect(!b2.contains(where: { $0.ip == "104.26.1.12" }))
        #expect(await scheduler.autoReverifyQueueRemainingCount() == 5)

        // Batch 3: final 5 entries, 0 remaining -> queue drained cleanly without infinite loop
        let b3 = await scheduler.popNextAutoReverifyBatch(now: now)
        #expect(b3.count == 5)
        #expect(b3.last?.ip == "104.26.1.25")
        #expect(await scheduler.autoReverifyQueueRemainingCount() == 0)
    }

    @Test("AppConfig.save restricts config.json permissions to 0600 (owner-only)")
    func configFileUsesOwnerOnlyPermissions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolConfigPerms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("config.json")
        var config = AppConfig()
        config.vlessShareURI = "vless://secret-uuid@example.com:443?type=ws&security=tls"
        try config.save(to: fileURL)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = try #require(attrs[.posixPermissions] as? Int)
        #expect(perms == 0o600)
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
