import Foundation
import Network

public struct TraceInfo: Sendable, Equatable {
    public let ip: String
    public let loc: String
    public let colo: String
    public let rawFields: [String: String]

    public init(ip: String, loc: String, colo: String, rawFields: [String: String] = [:]) {
        self.ip = ip
        self.loc = loc
        self.colo = colo
        self.rawFields = rawFields
    }
}

public struct DirectCheckService: Sendable {
    public static let defaultTraceIP = "172.66.44.217"
    /// Cross-subnet Cloudflare edge IPs used sequentially so a single ISP-throttled IP
    /// never blocks direct-exit verification.
    public static let fallbackTraceIPs: [String] = [
        "172.66.44.217",
        "104.21.0.155",
        "162.159.135.42",
        "104.18.32.7",
        "104.16.252.175"
    ]
    public static let defaultTraceHost = "www.cloudflare.com"
    public static let defaultTracePath = "/cdn-cgi/trace"

    private let client: BoundNetworkClient

    public init(client: BoundNetworkClient = BoundNetworkClient()) {
        self.client = client
    }

    /// Parses Cloudflare `/cdn-cgi/trace` key=value text into `TraceInfo`.
    public static func parseTrace(_ text: String) -> TraceInfo? {
        var fields: [String: String] = [:]
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { return }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                fields[key] = value
            }
        }

        guard let ip = fields["ip"], !ip.isEmpty,
              let loc = fields["loc"], !loc.isEmpty
        else {
            return nil
        }

        let colo = fields["colo"]?.uppercased() ?? "N/A"
        return TraceInfo(ip: ip, loc: loc.uppercased(), colo: colo, rawFields: fields)
    }

    /// Evaluates parsed trace info against expected country code and check setting.
    public static func evaluate(
        trace: TraceInfo,
        interfaceName: String,
        expectedCountryCode: String,
        checkDirectBeforeTest: Bool
    ) -> DirectCheckStatus {
        let expected = expectedCountryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !checkDirectBeforeTest || expected.isEmpty {
            return .direct(
                interfaceName: interfaceName,
                exitIP: trace.ip,
                countryCode: trace.loc,
                colo: trace.colo
            )
        }

        if trace.loc.uppercased() == expected {
            return .direct(
                interfaceName: interfaceName,
                exitIP: trace.ip,
                countryCode: trace.loc,
                colo: trace.colo
            )
        }

        return .proxySuspected(
            interfaceName: interfaceName,
            exitIP: trace.ip,
            countryCode: trace.loc,
            expectedCountryCode: expected,
            colo: trace.colo
        )
    }

    /// Performs a live direct-exit check against Cloudflare `/cdn-cgi/trace` via the bound physical interface,
    /// failing over across multiple Cloudflare subnets if any single edge IP is unreachable.
    public func checkDirect(
        config: AppConfig,
        interface: NWInterface? = nil,
        interfaceName: String? = nil,
        timeoutMs: Int = 6000,
        traceIPs: [String] = DirectCheckService.fallbackTraceIPs
    ) async -> DirectCheckStatus {
        let resolvedInterface: NWInterface
        let resolvedName: String

        if let interface {
            resolvedInterface = interface
            resolvedName = interfaceName ?? interface.name
        } else {
            guard let resolved = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
                return .failed(message: "未检测到可用的物理网卡")
            }
            resolvedInterface = resolved.interface
            resolvedName = resolved.info.name
        }

        let candidates = traceIPs.isEmpty ? [Self.defaultTraceIP] : traceIPs
        let perIPTimeoutMs = candidates.count > 1 ? max(1500, min(timeoutMs, 3500)) : max(1000, timeoutMs)
        var lastErrorMessage = "未知错误"

        for candidateIP in candidates {
            if Task.isCancelled {
                return .failed(message: "直连校验已取消")
            }
            do {
                let response = try await client.httpGetText(
                    ip: candidateIP,
                    port: 443,
                    host: Self.defaultTraceHost,
                    path: Self.defaultTracePath,
                    timeoutMs: perIPTimeoutMs,
                    interface: resolvedInterface
                )

                guard response.header.statusCode == 200 else {
                    lastErrorMessage = "直连校验返回 HTTP \(response.header.statusCode) (\(candidateIP))"
                    continue
                }

                guard let trace = Self.parseTrace(response.body) else {
                    lastErrorMessage = "无法解析 /cdn-cgi/trace 响应 (\(candidateIP))"
                    continue
                }

                return Self.evaluate(
                    trace: trace,
                    interfaceName: resolvedName,
                    expectedCountryCode: config.expectedCountryCode,
                    checkDirectBeforeTest: config.checkDirectBeforeTest
                )
            } catch {
                lastErrorMessage = "直连校验失败: \(error)"
                continue
            }
        }

        return .failed(message: lastErrorMessage)
    }
}
