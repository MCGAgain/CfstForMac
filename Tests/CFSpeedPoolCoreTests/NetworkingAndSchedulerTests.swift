import Foundation
import Network
import Testing
import Darwin
@testable import CFSpeedPoolCore

@Suite("HTTP Parsing & Chunked Decoding")
struct HTTPParsingTests {
    @Test("Parses HTTP headers, CF-Ray colo, Content-Length, and Location")
    func parseStandardHeaders() throws {
        let raw = """
        HTTP/1.1 302 Found\r
        Date: Sun, 28 Dec 2026 13:00:00 GMT\r
        CF-Ray: a71105414823e8ba-hkg\r
        Location: https://speed.cloudflare.com/__down?bytes=50000000\r
        Content-Length: 12345\r
        \r
        """
        let headerData = Data(raw.components(separatedBy: "\r\n\r\n")[0].utf8)
        let parsed = try #require(HTTPResponseParser.parseHeaders(from: headerData))

        #expect(parsed.statusCode == 302)
        #expect(parsed.isRedirect)
        #expect(parsed.cfRay == "a71105414823e8ba-hkg")
        #expect(parsed.colo == "HKG")
        #expect(parsed.contentLength == 12345)
        #expect(!parsed.isChunked)

        let baseURL = try #require(URL(string: "https://cf.xiu2.xyz/url"))
        let nextURL = try #require(HTTPResponseParser.resolveRedirect(location: parsed.location ?? "", currentURL: baseURL))
        #expect(nextURL.host == "speed.cloudflare.com")
        #expect(HTTPResponseParser.requestPath(for: nextURL) == "/__down?bytes=50000000")
    }

    @Test("Resolves relative redirect Location against current URL")
    func resolveRelativeRedirect() throws {
        let current = try #require(URL(string: "https://example.com/a/b"))
        let resolved = try #require(HTTPResponseParser.resolveRedirect(location: "/download/file.bin?x=1", currentURL: current))
        #expect(resolved.absoluteString == "https://example.com/download/file.bin?x=1")
    }

    @Test("Detects Transfer-Encoding: chunked and decodes split chunks accurately")
    func chunkedBodyDecodingAcrossSplits() throws {
        let rawHeaders = "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\nCF-Ray: 123456-NRT"
        let header = try #require(HTTPResponseParser.parseHeaders(from: Data(rawHeaders.utf8)))
        #expect(header.isChunked)
        #expect(header.colo == "NRT")

        let chunkedPayload = "5;ext=1\r\nHello\r\n7\r\n, World\r\n1\r\n!\r\n0\r\n\r\n"
        let bytes = Array(chunkedPayload.utf8)

        // Feed 2 bytes at a time to stress boundary handling
        var counter = ChunkedBodyCounter(maxCaptureBytes: 1024)
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 2, bytes.count)
            counter.feed(Data(bytes[offset..<end]))
            offset = end
        }

        #expect(counter.isFinished)
        #expect(counter.decodedBytes == 13)
        #expect(String(data: counter.capturedData, encoding: .utf8) == "Hello, World!")
    }
}

@Suite("Steady-State Download Speed Calculation")
struct SteadySpeedCalculationTests {
    @Test("Excludes 2s TCP slow-start warmup to measure steady-state speed (~6.0 MB/s)")
    func excludesSlowStartWarmup() {
        let mib: Double = 1_048_576.0
        let warmupBytes = Int64(0.8 * mib)
        let postWarmupBytes = Int64(48.0 * mib)
        let totalBytes = warmupBytes + postWarmupBytes

        let speed = BoundNetworkClient.computeSteadySpeedMBps(
            totalBytes: totalBytes,
            totalElapsed: 10.0,
            warmupBytes: warmupBytes,
            warmupElapsed: 2.0
        )

        #expect(abs(speed - 6.0) < 0.001)
    }

    @Test("Falls back to overall speed when download finishes before warmup completes")
    func fastCompletionBeforeWarmupFallsBackToOverall() {
        let totalBytes = Int64(12 * 1_048_576)
        let speed = BoundNetworkClient.computeSteadySpeedMBps(
            totalBytes: totalBytes,
            totalElapsed: 1.2,
            warmupBytes: nil,
            warmupElapsed: nil
        )

        #expect(abs(speed - 10.0) < 0.001)

        // Also falls back if post-warmup window is shorter than 1.0s
        let shortPostWarmupSpeed = BoundNetworkClient.computeSteadySpeedMBps(
            totalBytes: totalBytes,
            totalElapsed: 2.4,
            warmupBytes: Int64(8 * 1_048_576),
            warmupElapsed: 2.0
        )
        #expect(abs(shortPostWarmupSpeed - 5.0) < 0.001)
    }

    @Test("Falls back cleanly without negative or NaN when zero bytes arrive after warmup")
    func zeroBytesAfterWarmupFallsBackCleanly() {
        let warmupBytes = Int64(2 * 1_048_576)
        let stalledSpeed = BoundNetworkClient.computeSteadySpeedMBps(
            totalBytes: warmupBytes,
            totalElapsed: 10.0,
            warmupBytes: warmupBytes,
            warmupElapsed: 2.0
        )

        #expect(stalledSpeed.isFinite)
        #expect(stalledSpeed >= 0.0)
        #expect(abs(stalledSpeed - 0.2) < 0.001)

        let zeroTotalSpeed = BoundNetworkClient.computeSteadySpeedMBps(
            totalBytes: 0,
            totalElapsed: 10.0,
            warmupBytes: 0,
            warmupElapsed: 2.0
        )

        #expect(zeroTotalSpeed.isFinite)
        #expect(zeroTotalSpeed == 0.0)
    }
}

@Suite("DirectCheckService & InterfaceDetector")
struct DirectCheckAndInterfaceTests {
    @Test("Parses /cdn-cgi/trace and evaluates direct vs proxySuspected")
    func parseAndEvaluateTrace() throws {
        let traceText = """
        fl=21f123
        h=www.cloudflare.com
        ip=111.55.152.183
        ts=1735390000.123
        colo=HKG
        loc=CN
        """
        let info = try #require(DirectCheckService.parseTrace(traceText))
        #expect(info.ip == "111.55.152.183")
        #expect(info.loc == "CN")
        #expect(info.colo == "HKG")

        let directStatus = DirectCheckService.evaluate(
            trace: info,
            interfaceName: "en1",
            expectedCountryCode: "CN",
            checkDirectBeforeTest: true
        )
        #expect(directStatus == .direct(interfaceName: "en1", exitIP: "111.55.152.183", countryCode: "CN", colo: "HKG"))

        let proxyTrace = TraceInfo(ip: "198.44.63.140", loc: "US", colo: "LAX")
        let proxyStatus = DirectCheckService.evaluate(
            trace: proxyTrace,
            interfaceName: "en1",
            expectedCountryCode: "CN",
            checkDirectBeforeTest: true
        )
        #expect(proxyStatus == .proxySuspected(
            interfaceName: "en1",
            exitIP: "198.44.63.140",
            countryCode: "US",
            expectedCountryCode: "CN",
            colo: "LAX"
        ))

        let bypassedStatus = DirectCheckService.evaluate(
            trace: proxyTrace,
            interfaceName: "en1",
            expectedCountryCode: "CN",
            checkDirectBeforeTest: false
        )
        #expect(bypassedStatus == .direct(interfaceName: "en1", exitIP: "198.44.63.140", countryCode: "US", colo: "LAX"))

        #expect(DirectCheckService.parseTrace("garbage=only") == nil)
    }

    @Test("Filters virtual interfaces, link-local IPs, and non-running interfaces")
    func interfaceFilteringRules() {
        let upRunning = UInt32(IFF_UP | IFF_RUNNING)
        let virtuals = ["lo0", "utun8", "awdl0", "llw0", "bridge0", "ap1", "anpi0", "gif0", "stf0"]
        for name in virtuals {
            #expect(InterfaceDetector.isVirtualInterfaceName(name))
            #expect(!InterfaceDetector.isValidPhysicalCandidate(name: name, ipv4Address: "192.168.1.10", flags: upRunning))
        }

        #expect(InterfaceDetector.isLinkLocalIPv4("169.254.12.34"))
        #expect(!InterfaceDetector.isValidPhysicalCandidate(name: "en0", ipv4Address: "169.254.12.34", flags: upRunning))
        #expect(!InterfaceDetector.isValidPhysicalCandidate(name: "en0", ipv4Address: "192.168.1.10", flags: UInt32(IFF_UP)))
        #expect(InterfaceDetector.isValidPhysicalCandidate(name: "en1", ipv4Address: "192.168.88.148", flags: upRunning))
    }

    @Test("Raises RLIMIT_NOFILE soft limit cleanly")
    func raiseNofileLimit() {
        let current = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)
        #expect(current >= 256)
    }
}

@Suite("LANShareServer")
struct LANShareServerTests {
    @Test("Serves /pool.json, /pool.csv, /best.txt, 404, 405 on ephemeral port and stops cleanly")
    func lanShareServerEndpoints() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = IPPoolStore(fileURL: tempDir.appendingPathComponent("pool.json"))
        try await store.merge([
            DownloadResult(ip: "104.16.252.175", port: 443, avgLatencyMs: 95.0, lossRate: 0.0, downloadSpeedMBps: 12.5, colo: "HKG"),
            DownloadResult(ip: "104.16.252.176", port: 443, avgLatencyMs: 140.0, lossRate: 0.0, downloadSpeedMBps: 4.0, colo: "NRT")
        ], persist: false)

        let server = LANShareServer(poolStore: store)
        let port = try await server.start(port: 0)
        #expect(port > 0)
        #expect(await server.isRunning())
        #expect(await server.listeningPort() == port)

        let bestResp = try await localHTTPRequest(port: port, method: "GET", path: "/best.txt")
        #expect(bestResp.statusCode == 200)
        #expect(bestResp.body.trimmingCharacters(in: .whitespacesAndNewlines) == "104.16.252.175")

        let csvResp = try await localHTTPRequest(port: port, method: "GET", path: "/pool.csv")
        #expect(csvResp.statusCode == 200)
        #expect(csvResp.body.contains("104.16.252.175"))
        #expect(csvResp.body.contains("HKG"))

        let jsonResp = try await localHTTPRequest(port: port, method: "GET", path: "/pool.json")
        #expect(jsonResp.statusCode == 200)
        #expect(jsonResp.body.contains("\"104.16.252.175\""))

        let notFoundResp = try await localHTTPRequest(port: port, method: "GET", path: "/missing")
        #expect(notFoundResp.statusCode == 404)

        let methodNotAllowedResp = try await localHTTPRequest(port: port, method: "POST", path: "/pool.json")
        #expect(methodNotAllowedResp.statusCode == 405)

        await server.stop()
        #expect(!(await server.isRunning()))
        #expect(await server.listeningPort() == nil)
    }

    private func localHTTPRequest(port: UInt16, method: String, path: String) async throws -> (statusCode: Int, body: String) {
        let params = NWParameters.tcp
        params.preferNoProxies = true
        let conn = NWConnection(
            to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!),
            using: params
        )
        let queue = DispatchQueue(label: "CFSpeedPoolTests.localHTTP.\(UUID().uuidString)")
        defer { conn.cancel() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Box: @unchecked Sendable {
                let lock = NSLock()
                var done = false
            }
            let box = Box()
            conn.stateUpdateHandler = { state in
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.done else { return }
                switch state {
                case .ready:
                    box.done = true
                    continuation.resume()
                case .failed(let err):
                    box.done = true
                    continuation.resume(throwing: err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        let req = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                if let err { continuation.resume(throwing: err) } else { continuation.resume() }
            })
        }

        var responseData = Data()
        while true {
            let (chunk, isComplete): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (data, complete))
                    }
                }
            }
            if let chunk { responseData.append(chunk) }
            if isComplete { break }
        }

        let range = try #require(responseData.range(of: HTTPResponseParser.headerDelimiter))
        let header = try #require(HTTPResponseParser.parseHeaders(from: responseData.subdata(in: 0..<range.lowerBound)))
        let bodyData = responseData.subdata(in: range.upperBound..<responseData.endIndex)
        let body = String(data: bodyData, encoding: .utf8) ?? ""
        return (header.statusCode, body)
    }
}

@Suite("LoopScheduler")
struct LoopSchedulerTests {
    @Test("Automatic reverify skips fresh entries and only runs when entries exceed staleHours")
    func automaticReverifyRequiresStaleEntries() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CFSpeedPoolSchedulerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = AppConfig()
        config.reverifyEveryNRounds = 3
        config.staleHours = 2.0
        config.reverifyBatchSize = 10

        let store = IPPoolStore(fileURL: tempDir.appendingPathComponent("pool.json"), config: config)
        let scheduler = LoopScheduler(poolStore: store, config: config)
        let now = Date(timeIntervalSince1970: 1_700_020_000)

        // Empty pool -> automatic reverify should not trigger
        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == false)

        // Pool with only fresh entries (5 minutes old) -> automatic reverify skips; manual still triggers
        try await store.merge([
            DownloadResult(ip: "104.16.10.1", avgLatencyMs: 120, downloadSpeedMBps: 5.0, testedAt: now.addingTimeInterval(-300)),
            DownloadResult(ip: "104.16.10.2", avgLatencyMs: 150, downloadSpeedMBps: 4.0, testedAt: now.addingTimeInterval(-600))
        ], persist: false)

        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == false)
        #expect(await scheduler.shouldTriggerReverify(isManual: true, exploreRoundsSinceReverify: 0, now: now) == true)

        // Add a stale entry (3 hours old > 2.0 staleHours) -> automatic reverify triggers when round threshold is met
        try await store.merge([
            DownloadResult(ip: "104.16.10.3", avgLatencyMs: 180, downloadSpeedMBps: 3.0, testedAt: now.addingTimeInterval(-3600 * 3))
        ], persist: false)

        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 2, now: now) == false)
        #expect(await scheduler.shouldTriggerReverify(isManual: false, exploreRoundsSinceReverify: 3, now: now) == true)
    }
}

@Suite("Live TUN Bypass Integration Smoke Tests")
struct LiveIntegrationSmokeTests {
    @Test("DirectCheckService bypasses TUN and returns direct CN exit via physical interface")
    func liveDirectCheckBypass() async throws {
        let resolved = try #require(await InterfaceDetector.resolveNWInterface())
        let service = DirectCheckService()
        let config = AppConfig(expectedCountryCode: "CN", checkDirectBeforeTest: true)
        let status = await service.checkDirect(config: config, interface: resolved.interface, interfaceName: resolved.info.name)

        switch status {
        case .direct(let iface, let exitIP, let countryCode, let colo):
            #expect(iface == resolved.info.name)
            #expect(!exitIP.isEmpty)
            #expect(countryCode == "CN")
            #expect(!colo.isEmpty)
        default:
            Issue.record("Expected .direct(CN), got \(status)")
        }
    }

    @Test("BoundNetworkClient performs bound 1MB download from Cloudflare edge with CF-Ray")
    func liveBoundDownloadSmoke() async throws {
        let resolved = try #require(await InterfaceDetector.resolveNWInterface())
        let client = BoundNetworkClient()
        let url = try #require(URL(string: "https://speed.cloudflare.com/__down?bytes=1000000"))

        var chosenIP: String?
        var chosenMs: Double = 0
        for candidate in DirectCheckService.fallbackTraceIPs {
            if let ms = try? await client.tcpPing(ip: candidate, port: 443, timeoutMs: 3000, interface: resolved.interface),
               ms > 0.0 && ms < 3000.0 {
                chosenIP = candidate
                chosenMs = ms
                break
            }
        }
        let targetIP = try #require(chosenIP, "No fallback Cloudflare edge IP responded to TCPing")

        let result = try await client.downloadSpeedTest(
            ip: targetIP,
            port: 443,
            url: url,
            avgLatencyMs: chosenMs,
            lossRate: 0.0,
            durationSec: 8.0,
            interface: resolved.interface
        )

        #expect(result.ip == targetIP)
        #expect(result.bytesReceived == 1_000_000)
        #expect(result.downloadSpeedMBps > 0.0)
        #expect(result.colo != "N/A")
    }
}
