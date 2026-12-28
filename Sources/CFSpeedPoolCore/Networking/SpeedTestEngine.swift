import Foundation
import Network

public actor SpeedTestEngine {
    private let client: BoundNetworkClient

    public init(client: BoundNetworkClient = BoundNetworkClient()) {
        self.client = client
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
                            interface: interface,
                            client: client
                        )
                    }
                }
            }
        }

        let filtered = results.filter { result in
            guard result.isSuccess else { return false }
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
        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil
    ) async -> [DownloadResult] {
        guard !candidates.isEmpty, let testURL = URL(string: config.testURL) else {
            return []
        }

        let allowedColos = Set(
            config.coloFilter
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
                .filter { !$0.isEmpty }
        )

        var results: [DownloadResult] = []
        results.reserveCapacity(candidates.count)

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
                    earlyStopSec: 3.0,
                    earlyStopMinMBps: 0.05,
                    maxRedirects: 3,
                    interface: interface
                )

                guard download.bytesReceived > 0 else { continue }
                guard download.downloadSpeedMBps >= config.minSpeedMBps else { continue }
                if !allowedColos.isEmpty {
                    guard allowedColos.contains(download.colo.uppercased()) else { continue }
                }

                results.append(download)
            } catch {
                // Skip failed IP and continue serial download queue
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
        guard let testURL = URL(string: config.testURL) else { return nil }

        let probe = await Self.probeSingleIP(
            ip: ip,
            port: port,
            mode: config.testMode,
            testURL: testURL,
            pingCount: max(1, config.pingCount),
            timeoutMs: max(100, config.pingTimeoutMs),
            interface: interface,
            client: client
        )

        guard probe.isSuccess, probe.lossRate <= max(config.maxLossRate, 0.5) else {
            return nil
        }

        do {
            let download = try await client.downloadSpeedTest(
                ip: ip,
                port: port,
                url: testURL,
                avgLatencyMs: probe.avgLatencyMs,
                lossRate: probe.lossRate,
                fallbackColo: probe.colo,
                durationSec: config.downloadDurationSec,
                earlyStopSec: 3.0,
                earlyStopMinMBps: 0.05,
                maxRedirects: 3,
                interface: interface
            )
            guard download.bytesReceived > 0 else { return nil }
            return download
        } catch {
            return nil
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
        interface: NWInterface,
        client: BoundNetworkClient
    ) async -> ProbeResult {
        var latencies: [Double] = []
        latencies.reserveCapacity(pingCount)
        var detectedColo: String?

        for _ in 0..<pingCount {
            if Task.isCancelled { break }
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
            sent: pingCount,
            received: latencies.count,
            avgLatencyMs: avgMs,
            colo: detectedColo
        )
    }
}
