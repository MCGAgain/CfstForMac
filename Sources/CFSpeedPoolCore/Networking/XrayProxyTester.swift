import Darwin
import Foundation
import Network

public enum XrayProxyError: Error, Sendable, CustomStringConvertible {
    case xrayBinaryNotFound
    case invalidTestURL(String)
    case portAllocationFailed
    case xrayLaunchFailed(String)
    case xrayStartTimeout(String)
    case delayCheckFailed(String)
    case downloadFailed(String)
    case cancelled

    public var description: String {
        switch self {
        case .xrayBinaryNotFound:
            return "未找到 Xray 可执行文件（已检查 v2rayN 与 Homebrew 默认路径），请在设置中手动指定"
        case .invalidTestURL(let raw):
            return "代理测速 URL 无效：\(raw)"
        case .portAllocationFailed:
            return "无法分配本地临时监听端口"
        case .xrayLaunchFailed(let msg):
            return "启动 Xray 失败：\(msg)"
        case .xrayStartTimeout(let detail):
            return detail.isEmpty ? "Xray 本地代理端口启动超时" : "Xray 启动失败：\(detail)"
        case .delayCheckFailed(let msg):
            return "真连接延迟测试失败：\(msg)"
        case .downloadFailed(let msg):
            return "代理下载测速失败：\(msg)"
        case .cancelled:
            return "测试已取消"
        }
    }
}

public struct XrayBinaryInfo: Sendable, Equatable {
    public let path: String
    public let version: String?
    public let isAutoDetected: Bool

    public init(path: String, version: String?, isAutoDetected: Bool) {
        self.path = path
        self.version = version
        self.isAutoDetected = isAutoDetected
    }
}

public struct XrayProxyBenchmarkResult: Sendable, Equatable {
    public let realDelayMs: Double
    public let downloadSpeedMBps: Double
    public let bytesReceived: Int64
    public let elapsedSeconds: Double

    public init(
        realDelayMs: Double,
        downloadSpeedMBps: Double,
        bytesReceived: Int64,
        elapsedSeconds: Double
    ) {
        self.realDelayMs = realDelayMs
        self.downloadSpeedMBps = downloadSpeedMBps
        self.bytesReceived = bytesReceived
        self.elapsedSeconds = elapsedSeconds
    }
}

public struct XrayProxyTester: Sendable {
    public init() {}

    // MARK: - Xray Binary Discovery

    public static func defaultSearchPaths() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/Library/Application Support/v2rayN/bin/xray/xray",
            "/opt/homebrew/bin/xray",
            "/usr/local/bin/xray",
            "\(home)/.local/bin/xray"
        ]
    }

    public static func resolveXrayBinary(customPath: String? = nil) -> XrayBinaryInfo? {
        let fm = FileManager.default
        if let rawCustom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCustom.isEmpty {
            let expanded = (rawCustom as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return XrayBinaryInfo(
                    path: expanded,
                    version: detectXrayVersion(atPath: expanded),
                    isAutoDetected: false
                )
            }
            return nil
        }

        for candidate in defaultSearchPaths() {
            if fm.isExecutableFile(atPath: candidate) {
                return XrayBinaryInfo(
                    path: candidate,
                    version: detectXrayVersion(atPath: candidate),
                    isAutoDetected: true
                )
            }
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/xray"
                if fm.isExecutableFile(atPath: candidate) {
                    return XrayBinaryInfo(
                        path: candidate,
                        version: detectXrayVersion(atPath: candidate),
                        isAutoDetected: true
                    )
                }
            }
        }

        return nil
    }

    public static func detectXrayVersion(atPath path: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["version"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            let firstLine = text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let firstLine, !firstLine.isEmpty else { return nil }
            // e.g. "Xray 26.11.9 (Xray, Penetrates Everything.) ..." -> "Xray 26.11.9"
            if let parenIdx = firstLine.firstIndex(of: "(") {
                return firstLine[..<parenIdx].trimmingCharacters(in: .whitespaces)
            }
            return firstLine
        } catch {
            return nil
        }
    }

    // MARK: - Ephemeral Port Helper

    public static func allocateLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw XrayProxyError.portAllocationFailed
        }
        defer { close(fd) }

        var opt: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw XrayProxyError.portAllocationFailed
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            throw XrayProxyError.portAllocationFailed
        }

        let port = UInt16(bigEndian: boundAddr.sin_port)
        guard port > 0 else {
            throw XrayProxyError.portAllocationFailed
        }
        return port
    }

    // MARK: - End-to-End Proxy Benchmark

    /// Runs a real proxy delay (`generate_204`) + capped download speed test for a candidate Cloudflare IP
    /// through an isolated `PhysicalInterfaceTCPRelay` + ephemeral `xray` instance.
    public func benchmarkCandidateIP(
        ip: String,
        port: Int,
        vlessConfig: VLESSConfig,
        xrayBinaryPath: String,
        delayURL: URL,
        downloadURL: URL,
        maxDownloadDurationSec: Double,
        maxDownloadMB: Double,
        delayTimeoutSec: Double = 6.0,
        interface: NWInterface?
    ) async throws -> XrayProxyBenchmarkResult {
        try Task.checkCancellation()

        let relay = try PhysicalInterfaceTCPRelay(
            targetIP: ip,
            targetPort: port,
            interface: interface,
            connectTimeoutSeconds: max(3, Int(ceil(delayTimeoutSec)))
        )
        let relayPort = try await relay.start()
        defer { relay.stop() }

        let localHTTPPort = try Self.allocateLoopbackPort()
        let configData = try vlessConfig.buildXrayConfigJSON(
            localHTTPPort: localHTTPPort,
            relayPort: relayPort
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: xrayBinaryPath)
        process.arguments = ["run", "-c", "stdin:"]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw XrayProxyError.xrayLaunchFailed(error.localizedDescription)
        }

        defer {
            if process.isRunning {
                process.terminate()
            }
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
            }
        }

        // Write Xray JSON config via stdin (zero temp files, zero UUID in process args)
        stdinPipe.fileHandleForWriting.write(configData)
        try? stdinPipe.fileHandleForWriting.close()

        // Wait until xray's local HTTP inbound starts accepting TCP connections
        try await waitForLoopbackPortReady(port: localHTTPPort, process: process, stderrPipe: stderrPipe, timeoutSec: 3.0)

        try Task.checkCancellation()

        // Measure 1: Real proxy delay (matching v2rayN's 真连接延迟)
        let realDelayMs = try await measureProxyDelay(
            url: delayURL,
            proxyPort: localHTTPPort,
            timeoutSec: max(2.0, delayTimeoutSec)
        )

        try Task.checkCancellation()

        // Measure 2: Capped proxy download speed (stops on first hit of maxDurationSec OR maxDownloadMB)
        let maxBytes = maxDownloadMB > 0 ? Int64(maxDownloadMB * 1_048_576.0) : 0
        let dl = try await measureProxyDownload(
            url: downloadURL,
            proxyPort: localHTTPPort,
            maxDurationSec: max(1.0, maxDownloadDurationSec),
            maxBytes: maxBytes
        )

        return XrayProxyBenchmarkResult(
            realDelayMs: realDelayMs,
            downloadSpeedMBps: dl.speedMBps,
            bytesReceived: dl.bytesReceived,
            elapsedSeconds: dl.elapsedSeconds
        )
    }

    // MARK: - Private Helpers

    private func waitForLoopbackPortReady(
        port: UInt16,
        process: Process,
        stderrPipe: Pipe,
        timeoutSec: Double
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSec * 1_000_000_000.0)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                let errData = stderrPipe.fileHandleForReading.availableData
                let errText = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "进程已提前退出 (\(process.terminationStatus))"
                throw XrayProxyError.xrayStartTimeout(errText)
            }
            if isLoopbackPortListening(port: port) {
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw XrayProxyError.xrayStartTimeout("本地端口 127.0.0.1:\(port) 未在 \(Int(timeoutSec))s 内就绪")
    }

    private func isLoopbackPortListening(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private static func makeProxiedSessionConfiguration(
        proxyPort: UInt16,
        requestTimeoutSec: Double,
        resourceTimeoutSec: Double
    ) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = requestTimeoutSec
        cfg.timeoutIntervalForResource = resourceTimeoutSec
        cfg.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(proxyPort),
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": Int(proxyPort),
            "SOCKSEnable": 0
        ]
        return cfg
    }

    private func measureProxyDelay(
        url: URL,
        proxyPort: UInt16,
        timeoutSec: Double
    ) async throws -> Double {
        let cfg = Self.makeProxiedSessionConfiguration(
            proxyPort: proxyPort,
            requestTimeoutSec: timeoutSec,
            resourceTimeoutSec: timeoutSec + 1.0
        )
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeoutSec
        request.setValue(BoundNetworkClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let start = DispatchTime.now()
        do {
            let (_, response) = try await session.data(for: request)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000.0
            guard let http = response as? HTTPURLResponse else {
                throw XrayProxyError.delayCheckFailed("非 HTTP 响应")
            }
            guard (200...399).contains(http.statusCode) else {
                throw XrayProxyError.delayCheckFailed("HTTP \(http.statusCode)")
            }
            return elapsedMs
        } catch is CancellationError {
            throw XrayProxyError.cancelled
        } catch let err as XrayProxyError {
            throw err
        } catch {
            throw XrayProxyError.delayCheckFailed(error.localizedDescription)
        }
    }

    private func measureProxyDownload(
        url: URL,
        proxyPort: UInt16,
        maxDurationSec: Double,
        maxBytes: Int64
    ) async throws -> (speedMBps: Double, bytesReceived: Int64, elapsedSeconds: Double) {
        let connectTimeout = min(8.0, max(4.0, maxDurationSec))
        let cfg = Self.makeProxiedSessionConfiguration(
            proxyPort: proxyPort,
            requestTimeoutSec: connectTimeout,
            resourceTimeoutSec: maxDurationSec + connectTimeout + 2.0
        )

        let delegate = CappedProxyDownloadDelegate(
            maxDurationSec: maxDurationSec,
            maxBytes: maxBytes,
            earlyStopSec: min(3.0, max(1.5, maxDurationSec * 0.6)),
            earlyStopMinMBps: 0.05
        )
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: delegateQueue)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = connectTimeout
        request.setValue(BoundNetworkClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")

        let dataTask = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: dataTask, session: session, continuation: continuation)
                dataTask.resume()
            }
        } onCancel: {
            delegate.cancelExternal()
            session.invalidateAndCancel()
        }
    }
}

/// High-throughput `URLSessionDataDelegate` that stops downloading immediately when EITHER
/// `maxDurationSec` OR `maxBytes` is reached, excluding initial TCP slow-start warmup when possible.
private final class CappedProxyDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxDurationSec: Double
    private let maxBytes: Int64
    private let earlyStopSec: Double
    private let earlyStopMinMBps: Double
    private let warmupSec: Double

    private let lock = NSLock()
    private var continuation: CheckedContinuation<(speedMBps: Double, bytesReceived: Int64, elapsedSeconds: Double), Error>?
    private weak var task: URLSessionDataTask?
    private var session: URLSession?
    private var deadlineWorkItem: DispatchWorkItem?
    private var downloadStartNs: UInt64 = 0
    private var totalBytes: Int64 = 0
    private var warmupBytes: Int64?
    private var warmupElapsed: Double?
    private var reachedCap = false
    private var externallyCancelled = false
    private var httpStatusError: Int?
    private var finished = false

    init(
        maxDurationSec: Double,
        maxBytes: Int64,
        earlyStopSec: Double,
        earlyStopMinMBps: Double
    ) {
        self.maxDurationSec = max(0.5, maxDurationSec)
        self.maxBytes = max(0, maxBytes)
        self.earlyStopSec = earlyStopSec
        self.earlyStopMinMBps = earlyStopMinMBps
        self.warmupSec = min(1.0, max(0.5, maxDurationSec * 0.2))
    }

    func start(
        task: URLSessionDataTask,
        session: URLSession,
        continuation: CheckedContinuation<(speedMBps: Double, bytesReceived: Int64, elapsedSeconds: Double), Error>
    ) {
        lock.lock()
        self.task = task
        self.session = session
        self.continuation = continuation
        lock.unlock()
    }

    func cancelExternal() {
        lock.lock()
        externallyCancelled = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
        finishIfNeeded(result: .failure(XrayProxyError.cancelled))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            httpStatusError = -1
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            lock.lock()
            httpStatusError = http.statusCode
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let timerItem = DispatchWorkItem { [weak self, weak dataTask] in
            guard let self else { return }
            self.lock.lock()
            self.reachedCap = true
            self.lock.unlock()
            dataTask?.cancel()
        }

        lock.lock()
        downloadStartNs = nowNs
        deadlineWorkItem = timerItem
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + maxDurationSec,
            execute: timerItem
        )
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        var shouldStop = false

        lock.lock()
        if downloadStartNs == 0 {
            downloadStartNs = nowNs
        }
        totalBytes += Int64(data.count)
        let elapsed = max(0.001, Double(nowNs - downloadStartNs) / 1_000_000_000.0)

        if warmupBytes == nil && elapsed >= warmupSec {
            warmupBytes = totalBytes
            warmupElapsed = elapsed
        }

        if maxBytes > 0 && totalBytes >= maxBytes {
            reachedCap = true
            shouldStop = true
        } else if elapsed >= maxDurationSec {
            reachedCap = true
            shouldStop = true
        } else if elapsed >= earlyStopSec {
            let currentMBps = Double(totalBytes) / elapsed / 1_048_576.0
            if currentMBps < earlyStopMinMBps {
                reachedCap = true
                shouldStop = true
            }
        }
        lock.unlock()

        if shouldStop {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let nowNs = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        let cancelledExternally = externallyCancelled
        let capReached = reachedCap
        let statusErr = httpStatusError
        let bytes = totalBytes
        let startNs = downloadStartNs
        let wBytes = warmupBytes
        let wElapsed = warmupElapsed
        lock.unlock()

        if cancelledExternally {
            finishIfNeeded(result: .failure(XrayProxyError.cancelled))
            return
        }

        if let statusErr {
            finishIfNeeded(result: .failure(XrayProxyError.downloadFailed("HTTP \(statusErr)")))
            return
        }

        let elapsed = startNs > 0
            ? max(0.001, Double(nowNs - startNs) / 1_000_000_000.0)
            : 0.001

        if bytes > 0 && (error == nil || capReached) {
            let speedMBps = BoundNetworkClient.computeSteadySpeedMBps(
                totalBytes: bytes,
                totalElapsed: elapsed,
                warmupBytes: wBytes,
                warmupElapsed: wElapsed
            )
            finishIfNeeded(result: .success((speedMBps: speedMBps, bytesReceived: bytes, elapsedSeconds: elapsed)))
            return
        }

        let message = error?.localizedDescription ?? "未收到下载数据"
        finishIfNeeded(result: .failure(XrayProxyError.downloadFailed(message)))
    }

    private func finishIfNeeded(
        result: Result<(speedMBps: Double, bytesReceived: Int64, elapsedSeconds: Double), Error>
    ) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let timer = deadlineWorkItem
        deadlineWorkItem = nil
        let activeSession = session
        session = nil
        lock.unlock()

        timer?.cancel()
        activeSession?.invalidateAndCancel()
        cont?.resume(with: result)
    }
}
