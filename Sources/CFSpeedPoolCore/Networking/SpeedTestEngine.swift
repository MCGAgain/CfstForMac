import Foundation
import Network

public actor SpeedTestEngine {
    private let client: BoundNetworkClient
    private let xrayTester: XrayProxyTester

    public init(
        client: BoundNetworkClient = BoundNetworkClient(),
        xrayTester: XrayProxyTester = XrayProxyTester()
    ) {
        self.client = client
        self.xrayTester = xrayTester
    }

    // MARK: - Stage 1: Concurrent Latency & Packet Loss Probing

    public func runStage1Probes(
        ips: [String],
        config: AppConfig,
        interface: NWInterface,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> [ProbeResult] {
        guard !ips.isEmpty else { return [] }

        let total = ips.count
        let maxConcurrency = max(1, min(config.concurrency, 500))
        let client = self.client
        let testURL = URL(string: config.testURL)
        let pingCount = max(1, config.pingCount)
        let timeoutMs = max(100, config.pingTimeoutMs)
        let port = config.port
        let mode = config.testMode
        let allowedColos = config.effectiveAllowedColos

        var results: [ProbeResult] = []
        results.reserveCapacity(total)

        var nextIndex = 0
        var completed = 0

        await withTaskGroup(of: ProbeResult.self) { group in
            let initialBatch = min(maxConcurrency, total)
            for _ in 0..<initialBatch {
                let ip = ips[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.probeSingleIP(
                        ip: ip,
                        port: port,
                        mode: mode,
                        testURL: testURL,
                        pingCount: pingCount,
                        timeoutMs: timeoutMs,
                        allowedColos: allowedColos,
                        interface: interface,
                        client: client
                    )
                }
            }

            while let result = await group.next() {
                completed += 1
                results.append(result)
                onProgress?(completed, total)

                if !Task.isCancelled && nextIndex < total {
                    let ip = ips[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.probeSingleIP(
                            ip: ip,
                            port: port,
                            mode: mode,
                            testURL: testURL,
                            pingCount: pingCount,
                            timeoutMs: timeoutMs,
                            allowedColos: allowedColos,
                            interface: interface,
                            client: client
                        )
                    }
                }
            }
        }

        let filtered = results.filter { result in
            guard result.isSuccess else { return false }
            if !allowedColos.isEmpty {
                guard let colo = result.colo?.uppercased(), allowedColos.contains(colo) else {
                    return false
                }
            }
            guard result.lossRate <= config.maxLossRate else { return false }
            guard result.avgLatencyMs <= config.maxLatencyMs else { return false }
            guard result.avgLatencyMs >= config.minLatencyMs else { return false }
            return true
        }

        let sorted = filtered.sorted { lhs, rhs in
            if lhs.lossRate != rhs.lossRate {
                return lhs.lossRate < rhs.lossRate
            }
            if lhs.avgLatencyMs != rhs.avgLatencyMs {
                return lhs.avgLatencyMs < rhs.avgLatencyMs
            }
            return lhs.ip < rhs.ip
        }

        let limit = max(0, config.downloadCount)
        return Array(sorted.prefix(limit))
    }

    // MARK: - Stage 2: Strictly Serial Download Speed Test

    public func runStage2Downloads(
        candidates: [ProbeResult],
        config: AppConfig,
        interface: NWInterface,
        onRateLimited: (@Sendable (Int) -> Void)? = nil,
        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil
    ) async -> [DownloadResult] {
        guard !candidates.isEmpty else { return [] }

        switch config.benchmarkMode {
        case .directHTTP:
            return await runStage2DirectDownloads(
                candidates: candidates,
                config: config,
                interface: interface,
                onRateLimited: onRateLimited,
                onProgress: onProgress
            )
        case .vlessProxy:
            return await runStage2VLESSProxyDownloads(
                candidates: candidates,
                config: config,
                interface: interface,
                onProgress: onProgress
            )
        }
    }

    private func runStage2DirectDownloads(
        candidates: [ProbeResult],
        config: AppConfig,
        interface: NWInterface,
        onRateLimited: (@Sendable (Int) -> Void)? = nil,
        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil
    ) async -> [DownloadResult] {
        guard let testURL = URL(string: config.testURL) else {
            return []
        }

        let allowedColos = config.effectiveAllowedColos

        var results: [DownloadResult] = []
        results.reserveCapacity(candidates.count)
        var reported429 = false
        var saw403 = false

        let total = candidates.count
        for (index, probe) in candidates.enumerated() {
            if Task.isCancelled { break }
            onProgress?(probe.ip, index + 1, total)

            do {
                let download = try await client.downloadSpeedTest(
                    ip: probe.ip,
                    port: probe.port,
                    url: testURL,
                    avgLatencyMs: probe.avgLatencyMs,
                    lossRate: probe.lossRate,
                    fallbackColo: probe.colo,
                    durationSec: config.downloadDurationSec,
                    earlyStopSec: 4.0,
                    earlyStopMinMBps: 0.02,
                    maxRedirects: 3,
                    interface: interface
                )

                guard download.bytesReceived > 0 else { continue }
                guard download.downloadSpeedMBps >= config.minSpeedMBps else { continue }
                if !allowedColos.isEmpty {
                    guard allowedColos.contains(download.colo.uppercased()) else { continue }
                }

                results.append(download)
            } catch BoundNetworkError.unexpectedHTTPStatus(let code) {
                if code == 429 {
                    if !reported429 {
                        reported429 = true
                        onRateLimited?(429)
                    }
                } else if code == 403 {
                    saw403 = true
                }
                continue
            } catch {
                // Skip failed IP and continue serial download queue
                continue
            }
        }

        if results.isEmpty && !reported429 && saw403 {
            onRateLimited?(403)
        }

        return results
    }

    private func runStage2VLESSProxyDownloads(
        candidates: [ProbeResult],
        config: AppConfig,
        interface: NWInterface,
        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil
    ) async -> [DownloadResult] {
        guard let vlessConfig = try? VLESSConfig.parse(config.vlessShareURI),
              let binaryInfo = XrayProxyTester.resolveXrayBinary(customPath: config.xrayBinaryPath),
              let delayURL = URL(string: config.proxyDelayURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let downloadURL = URL(string: config.proxyDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            return []
        }

        let allowedColos = config.effectiveAllowedColos
        var results: [DownloadResult] = []
        results.reserveCapacity(candidates.count)

        let total = candidates.count
        for (index, probe) in candidates.enumerated() {
            if Task.isCancelled { break }
            onProgress?(probe.ip, index + 1, total)

            do {
                let proxyResult = try await xrayTester.benchmarkCandidateIP(
                    ip: probe.ip,
                    port: probe.port,
                    vlessConfig: vlessConfig,
                    xrayBinaryPath: binaryInfo.path,
                    delayURL: delayURL,
                    downloadURL: downloadURL,
                    maxDownloadDurationSec: config.proxyDownloadDurationSec,
                    maxDownloadMB: config.proxyDownloadMaxMB,
                    delayTimeoutSec: max(5.0, Double(config.pingTimeoutMs) * 3.0 / 1000.0),
                    interface: interface
                )

                guard proxyResult.bytesReceived > 0 else { continue }
                guard proxyResult.downloadSpeedMBps >= config.minSpeedMBps else { continue }
                let colo = probe.colo?.uppercased() ?? "N/A"
                if !allowedColos.isEmpty && colo != "N/A" {
                    guard allowedColos.contains(colo) else { continue }
                }

                results.append(
                    DownloadResult(
                        ip: probe.ip,
                        port: probe.port,
                        avgLatencyMs: proxyResult.realDelayMs,
                        lossRate: probe.lossRate,
                        downloadSpeedMBps: proxyResult.downloadSpeedMBps,
                        colo: colo,
                        bytesReceived: proxyResult.bytesReceived,
                        elapsedSeconds: proxyResult.elapsedSeconds,
                        testedAt: Date()
                    )
                )
            } catch {
                // Skip failed IP and continue serial proxy test queue
                continue
            }
        }

        return results
    }

    // MARK: - Single-IP Reverify Helper

    public func reverifySingle(
        ip: String,
        port: Int,
        config: AppConfig,
        interface: NWInterface
    ) async -> DownloadResult? {
        let allowedColos = config.effectiveAllowedColos
        let testURL = URL(string: config.testURL)

        let probe = await Self.probeSingleIP(
            ip: ip,
            port: port,
            mode: config.testMode,
            testURL: testURL,
            pingCount: max(1, config.pingCount),
            timeoutMs: max(100, config.pingTimeoutMs),
            allowedColos: allowedColos,
            interface: interface,
            client: client
        )

        guard probe.isSuccess, probe.lossRate <= max(config.maxLossRate, 0.5) else {
            return nil
        }
        if !allowedColos.isEmpty {
            guard let colo = probe.colo?.uppercased(), allowedColos.contains(colo) else {
                return nil
            }
        }

        switch config.benchmarkMode {
        case .directHTTP:
            guard let testURL else { return nil }
            do {
                let download = try await client.downloadSpeedTest(
                    ip: ip,
                    port: port,
                    url: testURL,
                    avgLatencyMs: probe.avgLatencyMs,
                    lossRate: probe.lossRate,
                    fallbackColo: probe.colo,
                    durationSec: config.downloadDurationSec,
                    earlyStopSec: 4.0,
                    earlyStopMinMBps: 0.02,
                    maxRedirects: 3,
                    interface: interface
                )
                guard download.bytesReceived > 0 else { return nil }
                if !allowedColos.isEmpty {
                    guard allowedColos.contains(download.colo.uppercased()) else { return nil }
                }
                return download
            } catch {
                return nil
            }

        case .vlessProxy:
            guard let vlessConfig = try? VLESSConfig.parse(config.vlessShareURI),
                  let binaryInfo = XrayProxyTester.resolveXrayBinary(customPath: config.xrayBinaryPath),
                  let delayURL = URL(string: config.proxyDelayURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let downloadURL = URL(string: config.proxyDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                return nil
            }

            do {
                let proxyResult = try await xrayTester.benchmarkCandidateIP(
                    ip: ip,
                    port: port,
                    vlessConfig: vlessConfig,
                    xrayBinaryPath: binaryInfo.path,
                    delayURL: delayURL,
                    downloadURL: downloadURL,
                    maxDownloadDurationSec: config.proxyDownloadDurationSec,
                    maxDownloadMB: config.proxyDownloadMaxMB,
                    delayTimeoutSec: max(5.0, Double(config.pingTimeoutMs) * 3.0 / 1000.0),
                    interface: interface
                )
                guard proxyResult.bytesReceived > 0 else { return nil }
                let colo = probe.colo?.uppercased() ?? "N/A"
                return DownloadResult(
                    ip: ip,
                    port: port,
                    avgLatencyMs: proxyResult.realDelayMs,
                    lossRate: probe.lossRate,
                    downloadSpeedMBps: proxyResult.downloadSpeedMBps,
                    colo: colo,
                    bytesReceived: proxyResult.bytesReceived,
                    elapsedSeconds: proxyResult.elapsedSeconds,
                    testedAt: Date()
                )
            } catch {
                return nil
            }
        }
    }

    // MARK: - Private Probe Helper

    private static func probeSingleIP(
        ip: String,
        port: Int,
        mode: ProbeMode,
        testURL: URL?,
        pingCount: Int,
        timeoutMs: Int,
        allowedColos: Set<String>,
        interface: NWInterface,
        client: BoundNetworkClient
    ) async -> ProbeResult {
        var latencies: [Double] = []
        latencies.reserveCapacity(pingCount)
        var detectedColo: String?
        var sentCount = 0

        if !allowedColos.isEmpty {
            // Stage 1 colo pre-filtering: ALWAYS probe CF-Ray via www.cloudflare.com/cdn-cgi/trace
            // (completely decoupled from config.testURL to avoid triggering 429 on download endpoints).
            if !Task.isCancelled {
                sentCount = 1
                do {
                    let res = try await client.probeColo(
                        ip: ip,
                        port: port,
                        timeoutMs: timeoutMs,
                        interface: interface
                    )
                    latencies.append(res.latencyMs)
                    detectedColo = res.colo?.uppercased()
                } catch {
                    // First probe failed -> detectedColo remains nil -> early-exit
                }
            }

            guard let colo = detectedColo, allowedColos.contains(colo) else {
                let avgMs: Double = latencies.isEmpty
                    ? Double.infinity
                    : latencies.reduce(0.0, +) / Double(latencies.count)
                return ProbeResult(
                    ip: ip,
                    port: port,
                    sent: sentCount,
                    received: latencies.count,
                    avgLatencyMs: avgMs,
                    colo: detectedColo
                )
            }

            // Colo matched: run remaining pingCount - 1 probes using configured mode.
            if pingCount > 1 {
                for _ in 1..<pingCount {
                    if Task.isCancelled { break }
                    sentCount += 1
                    do {
                        switch mode {
                        case .tcping:
                            let ms = try await client.tcpPing(
                                ip: ip,
                                port: port,
                                timeoutMs: timeoutMs,
                                interface: interface
                            )
                            latencies.append(ms)
                        case .httping:
                            if let url = testURL {
                                let res = try await client.httpHeadProbe(
                                    ip: ip,
                                    port: port,
                                    url: url,
                                    timeoutMs: timeoutMs,
                                    interface: interface
                                )
                                latencies.append(res.latencyMs)
                            } else {
                                let ms = try await client.tcpPing(
                                    ip: ip,
                                    port: port,
                                    timeoutMs: timeoutMs,
                                    interface: interface
                                )
                                latencies.append(ms)
                            }
                        }
                    } catch {
                        // Probe failed / timed out -> counted as packet loss
                    }
                }
            }

            let avgMs: Double = latencies.isEmpty
                ? Double.infinity
                : latencies.reduce(0.0, +) / Double(latencies.count)

            return ProbeResult(
                ip: ip,
                port: port,
                sent: sentCount,
                received: latencies.count,
                avgLatencyMs: avgMs,
                colo: detectedColo
            )
        }

        for _ in 0..<pingCount {
            if Task.isCancelled { break }
            sentCount += 1
            do {
                switch mode {
                case .tcping:
                    let ms = try await client.tcpPing(
                        ip: ip,
                        port: port,
                        timeoutMs: timeoutMs,
                        interface: interface
                    )
                    latencies.append(ms)
                case .httping:
                    if let url = testURL {
                        let res = try await client.httpHeadProbe(
                            ip: ip,
                            port: port,
                            url: url,
                            timeoutMs: timeoutMs,
                            interface: interface
                        )
                        latencies.append(res.latencyMs)
                        if detectedColo == nil, let c = res.colo {
                            detectedColo = c
                        }
                    } else {
                        let ms = try await client.tcpPing(
                            ip: ip,
                            port: port,
                            timeoutMs: timeoutMs,
                            interface: interface
                        )
                        latencies.append(ms)
                    }
                }
            } catch {
                // Probe failed / timed out -> counted as packet loss
            }
        }

        let avgMs: Double = latencies.isEmpty
            ? Double.infinity
            : latencies.reduce(0.0, +) / Double(latencies.count)

        return ProbeResult(
            ip: ip,
            port: port,
            sent: sentCount,
            received: latencies.count,
            avgLatencyMs: avgMs,
            colo: detectedColo
        )
    }
}
