import Foundation
import Network
import Security

public enum BoundNetworkError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidPort(Int)
    case invalidURL(String)
    case timeout(String)
    case connectionFailed(String)
    case invalidHTTPResponse(String)
    case unexpectedHTTPStatus(Int)
    case tooManyRedirects(Int)
    case cancelled

    public var description: String {
        switch self {
        case .invalidPort(let p): return "Invalid port: \(p)"
        case .invalidURL(let s): return "Invalid URL: \(s)"
        case .timeout(let s): return "Timeout: \(s)"
        case .connectionFailed(let s): return "Connection failed: \(s)"
        case .invalidHTTPResponse(let s): return "Invalid HTTP response: \(s)"
        case .unexpectedHTTPStatus(let code): return "Unexpected HTTP status: \(code)"
        case .tooManyRedirects(let count): return "Too many redirects (\(count))"
        case .cancelled: return "Cancelled"
        }
    }
}

public struct HTTPResponseHeader: Sendable, Equatable {
    public let statusLine: String
    public let statusCode: Int
    public let headers: [String: String]

    public init(statusLine: String, statusCode: Int, headers: [String: String]) {
        self.statusLine = statusLine
        self.statusCode = statusCode
        self.headers = headers
    }

    public var cfRay: String? {
        headers["cf-ray"]
    }

    public var colo: String? {
        HTTPResponseParser.extractColo(fromCFRay: cfRay)
    }

    public var location: String? {
        headers["location"]
    }

    public var isChunked: Bool {
        guard let te = headers["transfer-encoding"] else { return false }
        return te.lowercased().contains("chunked")
    }

    public var contentLength: Int64? {
        guard let raw = headers["content-length"] else { return nil }
        return Int64(raw.trimmingCharacters(in: .whitespaces))
    }

    public var isRedirect: Bool {
        statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308
    }
}

public enum HTTPResponseParser: Sendable {
    public static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    public static func parseHeaders(from headerData: Data) -> HTTPResponseHeader? {
        guard let text = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !statusLine.isEmpty else { return nil }

        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2,
              parts[0].uppercased().hasPrefix("HTTP/"),
              let statusCode = Int(parts[1])
        else {
            return nil
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = value
            }
        }

        return HTTPResponseHeader(statusLine: statusLine, statusCode: statusCode, headers: headers)
    }

    /// Extracts the Cloudflare 3-letter colo code from a `CF-Ray` header (e.g. `"a71105414823e8ba-HKG"` -> `"HKG"`).
    public static func extractColo(fromCFRay cfRay: String?) -> String? {
        guard let cfRay else { return nil }
        let trimmed = cfRay.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dashIndex = trimmed.lastIndex(of: "-") else { return nil }
        let suffix = trimmed[trimmed.index(after: dashIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else { return nil }
        return suffix.uppercased()
    }

    /// Resolves a redirect `Location` header relative to the current request URL.
    public static func resolveRedirect(location: String, currentURL: URL) -> URL? {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed, relativeTo: currentURL)?.absoluteURL
    }

    /// Builds an HTTP/1.1 request path including query string (defaulting to `"/"`).
    public static func requestPath(for url: URL) -> String {
        let basePath = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            return "\(basePath)?\(query)"
        }
        return basePath
    }
}

/// Incremental HTTP/1.1 `Transfer-Encoding: chunked` body byte counter and optional payload capturer.
public struct ChunkedBodyCounter: Sendable {
    private enum State: Sendable {
        case readingSizeLine
        case readingChunkData(remaining: Int)
        case readingChunkCRLF
        case finished
    }

    private var state: State = .readingSizeLine
    private var buffer = Data()
    private let maxCaptureBytes: Int

    public private(set) var decodedBytes: Int64 = 0
    public private(set) var capturedData = Data()
    public var isFinished: Bool {
        if case .finished = state { return true }
        return false
    }

    public init(maxCaptureBytes: Int = 0) {
        self.maxCaptureBytes = max(0, maxCaptureBytes)
    }

    public mutating func feed(_ chunk: Data) {
        guard !isFinished, !chunk.isEmpty else { return }
        buffer.append(chunk)

        let crlf = Data([0x0D, 0x0A])

        while !isFinished {
            switch state {
            case .readingSizeLine:
                guard let lineEnd = buffer.range(of: crlf) else { return }
                let lineData = buffer.subdata(in: buffer.startIndex..<lineEnd.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<lineEnd.upperBound)

                let lineStr = (String(data: lineData, encoding: .ascii) ?? "")
                    .split(separator: ";", maxSplits: 1)
                    .first
                    .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""

                guard let chunkSize = Int(lineStr, radix: 16), chunkSize >= 0 else {
                    state = .finished
                    return
                }

                if chunkSize == 0 {
                    state = .finished
                    return
                }
                state = .readingChunkData(remaining: chunkSize)

            case .readingChunkData(let remaining):
                guard !buffer.isEmpty else { return }
                let take = min(remaining, buffer.count)
                decodedBytes += Int64(take)
                if maxCaptureBytes > capturedData.count {
                    let capTake = min(take, maxCaptureBytes - capturedData.count)
                    capturedData.append(buffer.prefix(capTake))
                }
                buffer.removeFirst(take)
                let newRemaining = remaining - take
                if newRemaining == 0 {
                    state = .readingChunkCRLF
                } else {
                    state = .readingChunkData(remaining: newRemaining)
                }

            case .readingChunkCRLF:
                guard buffer.count >= 2 else { return }
                if buffer[buffer.startIndex] == 0x0D && buffer[buffer.index(after: buffer.startIndex)] == 0x0A {
                    buffer.removeFirst(2)
                }
                state = .readingSizeLine

            case .finished:
                return
            }
        }
    }
}

public struct HTTPTextResponse: Sendable, Equatable {
    public let header: HTTPResponseHeader
    public let body: String
    public let connectTimeMs: Double
}

public struct HTTPHeadProbeResult: Sendable, Equatable {
    public let latencyMs: Double
    public let statusCode: Int
    public let colo: String?
}

public struct BoundNetworkClient: Sendable {
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    public init() {}

    /// Builds `NWParameters` strictly bound to `interface` and bypassing both macOS System Proxy and TUN (`utun`).
    public static func makeBoundParameters(
        useTLS: Bool,
        sni: String?,
        interface: NWInterface,
        timeoutSeconds: Int
    ) -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(1, timeoutSeconds)

        let params: NWParameters
        if useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            if let sni, !sni.isEmpty {
                sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sni)
            }
            params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        } else {
            params = NWParameters(tls: nil, tcp: tcpOptions)
        }

        // Mandatory 3 flags verified in Phase 0 spike on macOS 27.4 under v2rayN System Proxy + TUN:
        params.preferNoProxies = true
        params.requiredInterface = interface
        params.prohibitedInterfaceTypes = [.other]
        return params
    }

    // MARK: - Stage 1 TCPing

    public func tcpPing(
        ip: String,
        port: Int = 443,
        timeoutMs: Int = 1500,
        interface: NWInterface
    ) async throws -> Double {
        try Task.checkCancellation()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
            throw BoundNetworkError.invalidPort(port)
        }

        let timeoutSec = max(0.1, Double(timeoutMs) / 1000.0)
        let params = Self.makeBoundParameters(
            useTLS: false,
            sni: nil,
            interface: interface,
            timeoutSeconds: max(1, Int(ceil(timeoutSec)))
        )
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(ip), port: nwPort),
            using: params
        )
        let queue = DispatchQueue(label: "CFSpeedPool.tcpPing.\(UUID().uuidString)")
        defer { connection.cancel() }

        return try await connectAndMeasure(connection: connection, queue: queue, timeoutSeconds: timeoutSec)
    }

    // MARK: - Stage 1 HTTPing (HEAD)

    public static let coloProbeURL = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!

    /// Lightweight Cloudflare colo probe that always hits `https://www.cloudflare.com/cdn-cgi/trace`
    /// (decoupled from any download test URL such as `speed.cloudflare.com`) and succeeds whenever a
    /// valid HTTP response with a `CF-Ray` header is returned.
    public func probeColo(
        ip: String,
        port: Int = 443,
        timeoutMs: Int = 1500,
        interface: NWInterface
    ) async throws -> HTTPHeadProbeResult {
        try await httpHeadProbe(
            ip: ip,
            port: port,
            url: Self.coloProbeURL,
            timeoutMs: timeoutMs,
            interface: interface,
            acceptAnyStatusWithCFRay: true
        )
    }

    public func httpHeadProbe(
        ip: String,
        port: Int = 443,
        url: URL,
        timeoutMs: Int = 1500,
        interface: NWInterface,
        acceptAnyStatusWithCFRay: Bool = false
    ) async throws -> HTTPHeadProbeResult {
        try Task.checkCancellation()
        guard let host = url.host, !host.isEmpty else {
            throw BoundNetworkError.invalidURL(url.absoluteString)
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
            throw BoundNetworkError.invalidPort(port)
        }

        let timeoutSec = max(0.2, Double(timeoutMs) / 1000.0)
        let params = Self.makeBoundParameters(
            useTLS: true,
            sni: host,
            interface: interface,
            timeoutSeconds: max(1, Int(ceil(timeoutSec)))
        )
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(ip), port: nwPort),
            using: params
        )
        let queue = DispatchQueue(label: "CFSpeedPool.httpHead.\(UUID().uuidString)")
        defer { connection.cancel() }

        let start = DispatchTime.now()
        _ = try await connectAndMeasure(connection: connection, queue: queue, timeoutSeconds: timeoutSec)

        let path = HTTPResponseParser.requestPath(for: url)
        let request = "HEAD \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: \(Self.defaultUserAgent)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        try await sendAll(Data(request.utf8), on: connection)

        let remaining = max(0.1, timeoutSec - elapsedSeconds(since: start))
        let (header, _) = try await receiveHeaders(on: connection, queue: queue, timeoutSeconds: remaining)
        let totalMs = elapsedMilliseconds(since: start)

        if acceptAnyStatusWithCFRay {
            let acceptableStatuses: Set<Int> = [200, 204, 301, 302, 403, 404]
            guard acceptableStatuses.contains(header.statusCode), header.colo != nil else {
                throw BoundNetworkError.unexpectedHTTPStatus(header.statusCode)
            }
        } else {
            guard header.statusCode == 200 || header.statusCode == 301 || header.statusCode == 302 || header.statusCode == 307 || header.statusCode == 308 else {
                throw BoundNetworkError.unexpectedHTTPStatus(header.statusCode)
            }
        }

        return HTTPHeadProbeResult(
            latencyMs: totalMs,
            statusCode: header.statusCode,
            colo: header.colo
        )
    }

    // MARK: - HTTP GET Text (Direct Check / Online IP Refresh)

    public func httpGetText(
        ip: String,
        port: Int = 443,
        host: String,
        path: String,
        timeoutMs: Int = 6000,
        interface: NWInterface,
        maxBodyBytes: Int = 1_048_576
    ) async throws -> HTTPTextResponse {
        try Task.checkCancellation()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
            throw BoundNetworkError.invalidPort(port)
        }

        let timeoutSec = max(0.5, Double(timeoutMs) / 1000.0)
        let params = Self.makeBoundParameters(
            useTLS: true,
            sni: host,
            interface: interface,
            timeoutSeconds: max(1, Int(ceil(timeoutSec)))
        )
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(ip), port: nwPort),
            using: params
        )
        let queue = DispatchQueue(label: "CFSpeedPool.httpGetText.\(UUID().uuidString)")
        defer { connection.cancel() }

        let overallStart = DispatchTime.now()
        let connectMs = try await connectAndMeasure(connection: connection, queue: queue, timeoutSeconds: timeoutSec)

        let normalizedPath = path.isEmpty ? "/" : path
        let request = "GET \(normalizedPath) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: \(Self.defaultUserAgent)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        try await sendAll(Data(request.utf8), on: connection)

        let headerTimeout = max(0.2, timeoutSec - elapsedSeconds(since: overallStart))
        let (header, leftover) = try await receiveHeaders(on: connection, queue: queue, timeoutSeconds: headerTimeout)

        var rawBody = Data()
        var chunkedCounter = ChunkedBodyCounter(maxCaptureBytes: maxBodyBytes)

        if header.isChunked {
            chunkedCounter.feed(leftover)
        } else {
            rawBody.append(leftover.prefix(maxBodyBytes))
        }

        let deadlineNs = overallStart.uptimeNanoseconds + UInt64(timeoutSec * 1_000_000_000.0)
        while true {
            try Task.checkCancellation()
            if header.isChunked && chunkedCounter.isFinished { break }
            if let cl = header.contentLength, Int64(rawBody.count) >= cl { break }
            if rawBody.count >= maxBodyBytes || chunkedCounter.capturedData.count >= maxBodyBytes { break }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs { break }
            let remaining = Double(deadlineNs - nowNs) / 1_000_000_000.0

            let (chunk, isComplete) = try await receiveChunk(
                on: connection,
                queue: queue,
                timeoutSeconds: remaining,
                treatErrorAsEOF: true
            )
            if let chunk, !chunk.isEmpty {
                if header.isChunked {
                    chunkedCounter.feed(chunk)
                } else {
                    let take = min(chunk.count, maxBodyBytes - rawBody.count)
                    if take > 0 {
                        rawBody.append(chunk.prefix(take))
                    }
                }
            }
            if isComplete { break }
        }

        let bodyData = header.isChunked ? chunkedCounter.capturedData : rawBody
        let bodyString = String(data: bodyData, encoding: .utf8) ?? String(data: bodyData, encoding: .isoLatin1) ?? ""
        return HTTPTextResponse(header: header, body: bodyString, connectTimeMs: connectMs)
    }

    // MARK: - Plain HTTP GET Text (LAN Peer Sync)

    /// Performs a plain HTTP/1.1 GET (no TLS) bound to `interface` (bypassing System Proxy and TUN).
    /// For loopback targets (`127.0.0.1`, `::1`, `localhost`), skips `requiredInterface` while still disabling proxies.
    public func httpGetPlainText(
        host: String,
        port: UInt16,
        path: String,
        timeoutMs: Int = 5000,
        interface: NWInterface?,
        maxBodyBytes: Int = 4_194_304
    ) async throws -> HTTPTextResponse {
        try Task.checkCancellation()
        guard let nwPort = NWEndpoint.Port(rawValue: port), port > 0 else {
            throw BoundNetworkError.invalidPort(Int(port))
        }

        let timeoutSec = max(0.5, Double(timeoutMs) / 1000.0)
        let isLoopback = host == "127.0.0.1" || host == "::1" || host.lowercased() == "localhost"
        let params: NWParameters
        if let interface, !isLoopback {
            params = Self.makeBoundParameters(
                useTLS: false,
                sni: nil,
                interface: interface,
                timeoutSeconds: max(1, Int(ceil(timeoutSec)))
            )
        } else {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = max(1, Int(ceil(timeoutSec)))
            let p = NWParameters(tls: nil, tcp: tcpOptions)
            p.preferNoProxies = true
            p.prohibitedInterfaceTypes = [.other]
            params = p
        }

        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
            using: params
        )
        let queue = DispatchQueue(label: "CFSpeedPool.httpGetPlainText.\(UUID().uuidString)")
        defer { connection.cancel() }

        let overallStart = DispatchTime.now()
        let connectMs = try await connectAndMeasure(connection: connection, queue: queue, timeoutSeconds: timeoutSec)

        let normalizedPath = path.isEmpty ? "/" : path
        let hostHeader = port == 80 ? host : "\(host):\(port)"
        let request = "GET \(normalizedPath) HTTP/1.1\r\nHost: \(hostHeader)\r\nUser-Agent: \(Self.defaultUserAgent)\r\nAccept: application/json, */*\r\nConnection: close\r\n\r\n"
        try await sendAll(Data(request.utf8), on: connection)

        let headerTimeout = max(0.2, timeoutSec - elapsedSeconds(since: overallStart))
        let (header, leftover) = try await receiveHeaders(on: connection, queue: queue, timeoutSeconds: headerTimeout)

        var rawBody = Data()
        var chunkedCounter = ChunkedBodyCounter(maxCaptureBytes: maxBodyBytes)

        if header.isChunked {
            chunkedCounter.feed(leftover)
        } else {
            rawBody.append(leftover.prefix(maxBodyBytes))
        }

        let deadlineNs = overallStart.uptimeNanoseconds + UInt64(timeoutSec * 1_000_000_000.0)
        while true {
            try Task.checkCancellation()
            if header.isChunked && chunkedCounter.isFinished { break }
            if let cl = header.contentLength, Int64(rawBody.count) >= cl { break }
            if rawBody.count >= maxBodyBytes || chunkedCounter.capturedData.count >= maxBodyBytes { break }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs { break }
            let remaining = Double(deadlineNs - nowNs) / 1_000_000_000.0

            let (chunk, isComplete) = try await receiveChunk(
                on: connection,
                queue: queue,
                timeoutSeconds: remaining,
                treatErrorAsEOF: true
            )
            if let chunk, !chunk.isEmpty {
                if header.isChunked {
                    chunkedCounter.feed(chunk)
                } else {
                    let take = min(chunk.count, maxBodyBytes - rawBody.count)
                    if take > 0 {
                        rawBody.append(chunk.prefix(take))
                    }
                }
            }
            if isComplete { break }
        }

        let bodyData = header.isChunked ? chunkedCounter.capturedData : rawBody
        let bodyString = String(data: bodyData, encoding: .utf8) ?? String(data: bodyData, encoding: .isoLatin1) ?? ""
        return HTTPTextResponse(header: header, body: bodyString, connectTimeMs: connectMs)
    }

    // MARK: - Stage 2 Serial Download Speed Test

    /// Computes steady-state download speed in MB/s by excluding the initial TCP slow-start warmup window
    /// when enough post-warmup measurement duration and bytes are available, falling back to overall speed otherwise.
    public static func computeSteadySpeedMBps(
        totalBytes: Int64,
        totalElapsed: Double,
        warmupBytes: Int64?,
        warmupElapsed: Double?
    ) -> Double {
        let overall = Double(max(0, totalBytes)) / max(0.001, totalElapsed) / 1_048_576.0
        if let wb = warmupBytes, let we = warmupElapsed,
           totalElapsed - we >= 1.0,
           totalBytes > wb {
            return Double(totalBytes - wb) / (totalElapsed - we) / 1_048_576.0
        }
        return overall
    }

    public func downloadSpeedTest(
        ip: String,
        port: Int = 443,
        url: URL,
        avgLatencyMs: Double = 0.0,
        lossRate: Double = 0.0,
        fallbackColo: String? = nil,
        durationSec: Double = 8.0,
        earlyStopSec: Double = 3.0,
        earlyStopMinMBps: Double = 0.05,
        maxRedirects: Int = 3,
        interface: NWInterface
    ) async throws -> DownloadResult {
        try Task.checkCancellation()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
            throw BoundNetworkError.invalidPort(port)
        }

        var currentURL = url
        var redirectsFollowed = 0
        var lastColo = fallbackColo

        while true {
            try Task.checkCancellation()
            guard let host = currentURL.host, !host.isEmpty else {
                throw BoundNetworkError.invalidURL(currentURL.absoluteString)
            }

            let connectTimeoutSec = min(6.0, max(2.0, durationSec))
            let params = Self.makeBoundParameters(
                useTLS: true,
                sni: host,
                interface: interface,
                timeoutSeconds: max(1, Int(ceil(connectTimeoutSec)))
            )
            let connection = NWConnection(
                to: .hostPort(host: NWEndpoint.Host(ip), port: nwPort),
                using: params
            )
            let queue = DispatchQueue(label: "CFSpeedPool.download.\(UUID().uuidString)")

            do {
                _ = try await connectAndMeasure(connection: connection, queue: queue, timeoutSeconds: connectTimeoutSec)

                let path = HTTPResponseParser.requestPath(for: currentURL)
                let request = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: \(Self.defaultUserAgent)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                try await sendAll(Data(request.utf8), on: connection)

                let (header, leftover) = try await receiveHeaders(on: connection, queue: queue, timeoutSeconds: connectTimeoutSec)
                if let c = header.colo {
                    lastColo = c
                }

                // Follow same-IP redirect (updating Host & TLS SNI without DNS)
                if header.isRedirect, let location = header.location {
                    connection.cancel()
                    guard redirectsFollowed < maxRedirects else {
                        throw BoundNetworkError.tooManyRedirects(redirectsFollowed + 1)
                    }
                    guard let nextURL = HTTPResponseParser.resolveRedirect(location: location, currentURL: currentURL) else {
                        throw BoundNetworkError.invalidURL(location)
                    }
                    currentURL = nextURL
                    redirectsFollowed += 1
                    continue
                }

                guard header.statusCode == 200 || header.statusCode == 206 else {
                    connection.cancel()
                    throw BoundNetworkError.unexpectedHTTPStatus(header.statusCode)
                }

                // Stream response body up to durationSec
                let downloadStart = DispatchTime.now()
                let effectiveDuration = max(0.5, durationSec)
                let warmupSec = min(2.0, effectiveDuration * 0.25)
                let deadlineNs = downloadStart.uptimeNanoseconds + UInt64(effectiveDuration * 1_000_000_000.0)

                var totalBodyBytes: Int64 = 0
                var warmupBytes: Int64?
                var warmupElapsed: Double?
                var chunkedCounter = ChunkedBodyCounter(maxCaptureBytes: 0)

                if !leftover.isEmpty {
                    if header.isChunked {
                        chunkedCounter.feed(leftover)
                        totalBodyBytes = chunkedCounter.decodedBytes
                    } else {
                        totalBodyBytes += Int64(leftover.count)
                    }
                }

                while true {
                    try Task.checkCancellation()
                    if header.isChunked && chunkedCounter.isFinished { break }
                    if let cl = header.contentLength, totalBodyBytes >= cl { break }

                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    if nowNs >= deadlineNs { break }

                    let elapsed = Double(nowNs - downloadStart.uptimeNanoseconds) / 1_000_000_000.0
                    if elapsed >= earlyStopSec {
                        let currentMBps = Double(totalBodyBytes) / elapsed / 1_048_576.0
                        if currentMBps < earlyStopMinMBps {
                            break
                        }
                    }

                    let remaining = Double(deadlineNs - nowNs) / 1_000_000_000.0
                    let (chunk, isComplete) = try await receiveChunk(
                        on: connection,
                        queue: queue,
                        timeoutSeconds: remaining,
                        treatErrorAsEOF: true
                    )

                    if let chunk, !chunk.isEmpty {
                        if header.isChunked {
                            chunkedCounter.feed(chunk)
                            totalBodyBytes = chunkedCounter.decodedBytes
                        } else {
                            totalBodyBytes += Int64(chunk.count)
                        }
                    }

                    if warmupBytes == nil {
                        let postChunkElapsed = elapsedSeconds(since: downloadStart)
                        if postChunkElapsed >= warmupSec {
                            warmupBytes = totalBodyBytes
                            warmupElapsed = postChunkElapsed
                        }
                    }

                    if isComplete { break }
                }

                connection.cancel()

                let finalElapsed = max(0.001, elapsedSeconds(since: downloadStart))
                let speedMBps = Self.computeSteadySpeedMBps(
                    totalBytes: totalBodyBytes,
                    totalElapsed: finalElapsed,
                    warmupBytes: warmupBytes,
                    warmupElapsed: warmupElapsed
                )

                return DownloadResult(
                    ip: ip,
                    port: port,
                    avgLatencyMs: avgLatencyMs,
                    lossRate: lossRate,
                    downloadSpeedMBps: speedMBps,
                    colo: lastColo ?? "N/A",
                    bytesReceived: totalBodyBytes,
                    elapsedSeconds: finalElapsed,
                    testedAt: Date()
                )
            } catch {
                connection.cancel()
                throw error
            }
        }
    }

    // MARK: - Low-level NWConnection Helpers

    private func connectAndMeasure(
        connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: Double
    ) async throws -> Double {
        let start = DispatchTime.now()

        final class ConnectBox: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            var timeoutItem: DispatchWorkItem?
            var lastWaiting: String?
            var continuation: CheckedContinuation<Double, Error>?

            func finish(with result: Result<Double, Error>, cancelConnection: NWConnection? = nil) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let cont = continuation
                continuation = nil
                let item = timeoutItem
                timeoutItem = nil
                lock.unlock()

                item?.cancel()
                cancelConnection?.cancel()
                cont?.resume(with: result)
            }
        }

        let box = ConnectBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.lock.lock()
                if box.done {
                    box.lock.unlock()
                    continuation.resume(throwing: BoundNetworkError.cancelled)
                    return
                }
                box.continuation = continuation
                box.lock.unlock()

                let timeoutItem = DispatchWorkItem {
                    box.lock.lock()
                    let waitMsg = box.lastWaiting
                    box.lock.unlock()
                    let suffix = waitMsg.map { " (\($0))" } ?? ""
                    box.finish(with: .failure(BoundNetworkError.timeout("connect\(suffix)")), cancelConnection: connection)
                }
                box.lock.lock()
                box.timeoutItem = timeoutItem
                box.lock.unlock()
                queue.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timeoutItem)

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000.0
                        box.finish(with: .success(ms))
                    case .failed(let error):
                        box.finish(with: .failure(BoundNetworkError.connectionFailed("\(error)")), cancelConnection: connection)
                    case .waiting(let error):
                        box.lock.lock()
                        box.lastWaiting = "\(error)"
                        box.lock.unlock()
                    case .cancelled:
                        box.finish(with: .failure(BoundNetworkError.cancelled))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            box.finish(with: .failure(BoundNetworkError.cancelled), cancelConnection: connection)
        }
    }

    private func sendAll(_ data: Data, on connection: NWConnection) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: BoundNetworkError.connectionFailed("send: \(error)"))
                    } else {
                        continuation.resume()
                    }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private func receiveHeaders(
        on connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        maxHeaderBytes: Int = 65536
    ) async throws -> (HTTPResponseHeader, Data) {
        let start = DispatchTime.now()
        let deadlineNs = start.uptimeNanoseconds + UInt64(max(0.1, timeoutSeconds) * 1_000_000_000.0)
        var buffer = Data()

        while true {
            try Task.checkCancellation()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                throw BoundNetworkError.timeout("reading HTTP headers")
            }
            let remaining = Double(deadlineNs - nowNs) / 1_000_000_000.0
            let (chunk, isComplete) = try await receiveChunk(
                on: connection,
                queue: queue,
                timeoutSeconds: remaining,
                treatErrorAsEOF: false
            )

            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
                if let range = buffer.range(of: HTTPResponseParser.headerDelimiter) {
                    let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                    let leftover = buffer.subdata(in: range.upperBound..<buffer.endIndex)
                    guard let parsed = HTTPResponseParser.parseHeaders(from: headerData) else {
                        throw BoundNetworkError.invalidHTTPResponse("Malformed HTTP status line or headers")
                    }
                    return (parsed, leftover)
                }
                if buffer.count > maxHeaderBytes {
                    throw BoundNetworkError.invalidHTTPResponse("HTTP headers exceeded \(maxHeaderBytes) bytes")
                }
            }

            if isComplete {
                throw BoundNetworkError.invalidHTTPResponse("Connection closed before HTTP headers completed")
            }
        }
    }

    private func receiveChunk(
        on connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        treatErrorAsEOF: Bool
    ) async throws -> (Data?, Bool) {
        final class ReceiveBox: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            var timer: DispatchWorkItem?
            var continuation: CheckedContinuation<(Data?, Bool), Error>?

            func finish(with result: Result<(Data?, Bool), Error>) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let cont = continuation
                continuation = nil
                let item = timer
                timer = nil
                lock.unlock()

                item?.cancel()
                cont?.resume(with: result)
            }
        }

        let box = ReceiveBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.lock.lock()
                if box.done {
                    box.lock.unlock()
                    continuation.resume(throwing: BoundNetworkError.cancelled)
                    return
                }
                box.continuation = continuation
                box.lock.unlock()

                let timer = DispatchWorkItem {
                    if treatErrorAsEOF {
                        box.finish(with: .success((nil, true)))
                    } else {
                        box.finish(with: .failure(BoundNetworkError.timeout("receive")))
                    }
                }
                box.lock.lock()
                box.timer = timer
                box.lock.unlock()
                queue.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timer)

                connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) { data, _, isComplete, error in
                    if let error {
                        if treatErrorAsEOF {
                            box.finish(with: .success((data, true)))
                        } else {
                            box.finish(with: .failure(BoundNetworkError.connectionFailed("receive: \(error)")))
                        }
                    } else {
                        box.finish(with: .success((data, isComplete)))
                    }
                }
            }
        } onCancel: {
            connection.cancel()
            box.finish(with: .failure(BoundNetworkError.cancelled))
        }
    }

    private func elapsedSeconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000.0
    }

    private func elapsedMilliseconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000.0
    }
}
