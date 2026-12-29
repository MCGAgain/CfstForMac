import Foundation
import Network

public struct DiscoveredLANPeer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16

    public var endpointString: String { "\(host):\(port)" }

    public init(id: String? = nil, name: String, host: String, port: UInt16) {
        self.id = id ?? "\(host):\(port)"
        self.name = name
        self.host = host
        self.port = port
    }
}

public enum LANPoolSyncError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidPeerEndpoint(String)
    case noPhysicalInterface
    case unexpectedHTTPStatus(Int)
    case invalidPoolPayload(String)

    public var description: String {
        switch self {
        case .invalidPeerEndpoint(let raw):
            return "Invalid peer endpoint: \(raw)"
        case .noPhysicalInterface:
            return "No available physical network interface"
        case .unexpectedHTTPStatus(let code):
            return "Peer returned HTTP \(code)"
        case .invalidPoolPayload(let message):
            return "Invalid peer pool JSON: \(message)"
        }
    }
}

public struct PeerSyncResult: Identifiable, Sendable, Equatable {
    public var id: String { peer }
    public let peer: String
    public let success: Bool
    public let summary: PeerMergeSummary?
    public let errorMessage: String?

    public init(
        peer: String,
        success: Bool,
        summary: PeerMergeSummary? = nil,
        errorMessage: String? = nil
    ) {
        self.peer = peer
        self.success = success
        self.summary = summary
        self.errorMessage = errorMessage
    }
}

public struct PeerSyncBatchResult: Sendable, Equatable {
    public let results: [PeerSyncResult]
    public let totalSummary: PeerMergeSummary
    public let syncedAt: Date

    public var succeededCount: Int { results.filter(\.success).count }
    public var failedCount: Int { results.filter { !$0.success }.count }

    public init(
        results: [PeerSyncResult],
        totalSummary: PeerMergeSummary,
        syncedAt: Date = Date()
    ) {
        self.results = results
        self.totalSummary = totalSummary
        self.syncedAt = syncedAt
    }
}

/// Discovers sibling `CFSpeedPool` instances advertising `_cfspeedpool._tcp` on the local LAN via `NWBrowser`.
public final class LANPeerBrowser: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "CFSpeedPool.LANPeerBrowser")
    private var browser: NWBrowser?
    private var activeResolutions: [String: NWConnection] = [:]
    private var resolvedByKey: [String: DiscoveredLANPeer] = [:]
    private var onChange: (@Sendable ([DiscoveredLANPeer]) -> Void)?
    private var localPort: UInt16?
    private var localIPv4s: Set<String> = []
    private var isRunning = false

    public init() {}

    deinit {
        stop()
    }

    public func currentPeers() -> [DiscoveredLANPeer] {
        lock.lock()
        defer { lock.unlock() }
        return sortedPeersLocked()
    }

    /// Starts browsing for `_cfspeedpool._tcp` services on the LAN and resolves each peer to IPv4 + port,
    /// filtering out this Mac's own instance.
    public func start(
        localPort: UInt16? = nil,
        onChange: @escaping @Sendable ([DiscoveredLANPeer]) -> Void
    ) {
        stop()

        let physicalIPs = Set(InterfaceDetector.detectPhysicalInterfaces().map(\.ipv4Address))
        let selfIPs = physicalIPs.union(["127.0.0.1", "::1"])

        let params = NWParameters.tcp
        params.includePeerToPeer = false
        params.preferNoProxies = true
        params.prohibitedInterfaceTypes = [.other]

        let newBrowser = NWBrowser(
            for: .bonjour(type: LANShareServer.bonjourServiceType, domain: nil),
            using: params
        )

        lock.lock()
        self.browser = newBrowser
        self.onChange = onChange
        self.localPort = localPort
        self.localIPv4s = selfIPs
        self.resolvedByKey.removeAll()
        self.isRunning = true
        lock.unlock()

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handleBrowseResults(results)
        }

        newBrowser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.stop()
            }
        }

        newBrowser.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let activeBrowser = browser
        let connections = Array(activeResolutions.values)
        browser = nil
        activeResolutions.removeAll()
        resolvedByKey.removeAll()
        onChange = nil
        isRunning = false
        lock.unlock()

        activeBrowser?.browseResultsChangedHandler = nil
        activeBrowser?.stateUpdateHandler = nil
        activeBrowser?.cancel()
        for conn in connections {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
    }

    /// One-shot LAN discovery helper that browses for `timeoutSeconds` and returns discovered peers.
    public static func discoverOnce(
        timeoutSeconds: Double = 2.5,
        localPort: UInt16? = nil
    ) async -> [DiscoveredLANPeer] {
        let browser = LANPeerBrowser()
        browser.start(localPort: localPort) { _ in }
        defer { browser.stop() }
        let nanos = UInt64(max(0.2, timeoutSeconds) * 1_000_000_000.0)
        try? await Task.sleep(nanoseconds: nanos)
        return browser.currentPeers()
    }

    // MARK: - Private Resolution

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var currentKeys = Set<String>()
        var endpointsToResolve: [(key: String, name: String, endpoint: NWEndpoint)] = []

        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }

        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            let key = "\(name).\(type).\(domain)"
            currentKeys.insert(key)
            if resolvedByKey[key] == nil && activeResolutions[key] == nil {
                endpointsToResolve.append((key: key, name: name, endpoint: result.endpoint))
            }
        }

        var removedAny = false
        for existingKey in Array(resolvedByKey.keys) where !currentKeys.contains(existingKey) {
            resolvedByKey.removeValue(forKey: existingKey)
            removedAny = true
        }
        for activeKey in Array(activeResolutions.keys) where !currentKeys.contains(activeKey) {
            if let conn = activeResolutions.removeValue(forKey: activeKey) {
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
        }
        let callback = removedAny ? onChange : nil
        let snapshot = removedAny ? sortedPeersLocked() : []
        lock.unlock()

        if let callback {
            callback(snapshot)
        }

        for item in endpointsToResolve {
            resolveEndpoint(key: item.key, name: item.name, endpoint: item.endpoint)
        }
    }

    private func resolveEndpoint(key: String, name: String, endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        params.preferNoProxies = true
        params.prohibitedInterfaceTypes = [.other]
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }

        let conn = NWConnection(to: endpoint, using: params)

        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        activeResolutions[key] = conn
        lock.unlock()

        final class ResolveTimeoutBox: @unchecked Sendable {
            let lock = NSLock()
            var item: DispatchWorkItem?
            func cancel() {
                lock.lock()
                let work = item
                item = nil
                lock.unlock()
                work?.cancel()
            }
        }

        let timeoutBox = ResolveTimeoutBox()
        let resolveQueue = DispatchQueue(label: "CFSpeedPool.LANPeerBrowser.resolve.\(UUID().uuidString)")
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.finishResolution(key: key, connection: conn, peer: nil)
        }
        timeoutBox.lock.lock()
        timeoutBox.item = timeoutItem
        timeoutBox.lock.unlock()
        resolveQueue.asyncAfter(deadline: .now() + 3.0, execute: timeoutItem)

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                timeoutBox.cancel()
                let resolvedPeer = self?.extractPeer(name: name, from: conn.currentPath?.remoteEndpoint)
                self?.finishResolution(key: key, connection: conn, peer: resolvedPeer)
            case .failed, .cancelled:
                timeoutBox.cancel()
                self?.finishResolution(key: key, connection: conn, peer: nil)
            default:
                break
            }
        }
        conn.start(queue: resolveQueue)
    }

    private func extractPeer(name: String, from remoteEndpoint: NWEndpoint?) -> DiscoveredLANPeer? {
        guard case .hostPort(let host, let port) = remoteEndpoint else { return nil }
        let rawHost: String
        switch host {
        case .ipv4(let ipv4):
            rawHost = "\(ipv4)"
        case .ipv6(let ipv6):
            rawHost = "\(ipv6)"
        case .name(let hostname, _):
            rawHost = hostname
        @unknown default:
            return nil
        }

        // Strip interface scope suffix like "%en0" if present.
        let cleanHost = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
        let portValue = port.rawValue
        guard !cleanHost.isEmpty, portValue > 0 else { return nil }

        lock.lock()
        let isLocalHost = localIPv4s.contains(cleanHost)
        let configuredLocalPort = localPort
        lock.unlock()

        if isLocalHost {
            if configuredLocalPort == nil || configuredLocalPort == portValue {
                return nil
            }
        }

        return DiscoveredLANPeer(name: name, host: cleanHost, port: portValue)
    }

    private func finishResolution(key: String, connection: NWConnection, peer: DiscoveredLANPeer?) {
        connection.stateUpdateHandler = nil
        connection.cancel()

        lock.lock()
        activeResolutions.removeValue(forKey: key)
        guard isRunning else {
            lock.unlock()
            return
        }
        var changed = false
        if let peer {
            if resolvedByKey[key] != peer {
                resolvedByKey[key] = peer
                changed = true
            }
        }
        let callback = changed ? onChange : nil
        let snapshot = changed ? sortedPeersLocked() : []
        lock.unlock()

        if let callback {
            callback(snapshot)
        }
    }

    private func sortedPeersLocked() -> [DiscoveredLANPeer] {
        var uniqueByEndpoint: [String: DiscoveredLANPeer] = [:]
        for peer in resolvedByKey.values {
            uniqueByEndpoint[peer.endpointString] = peer
        }
        return uniqueByEndpoint.values.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.endpointString < rhs.endpointString
        }
    }
}

/// Fetches `/pool.json` from LAN peers via `BoundNetworkClient` (plain HTTP, bypassing System Proxy & TUN)
/// and merges them into `IPPoolStore`.
public struct LANPoolSyncService: Sendable {
    public static let defaultPort: UInt16 = 18080

    private let client: BoundNetworkClient

    public init(client: BoundNetworkClient = BoundNetworkClient()) {
        self.client = client
    }

    /// Normalizes a peer endpoint string such as:
    /// - `"192.168.88.10:18080"`
    /// - `"http://192.168.88.10:18080"`
    /// - `"http://192.168.88.10:18080/pool.json"`
    /// - `"192.168.88.10"` (defaults port to `18080`)
    public static func normalizePeerEndpoint(_ raw: String) -> (host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }

        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "http://\(trimmed)"
        }

        guard let components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            return nil
        }

        if let explicitPort = components.port {
            guard explicitPort > 0 && explicitPort <= Int(UInt16.max) else { return nil }
            return (host: host, port: UInt16(explicitPort))
        }

        return (host: host, port: defaultPort)
    }

    /// Fetches `[PoolEntry]` from `GET /pool.json` on the given peer using `BoundNetworkClient`
    /// with plain HTTP/1.1 (`useTLS: false`, `preferNoProxies = true`, `requiredInterface = interface`, `prohibitedInterfaceTypes = [.other]`).
    public func fetchPool(
        from peer: String,
        interface: NWInterface,
        timeoutMs: Int = 5000
    ) async throws -> [PoolEntry] {
        guard let normalized = Self.normalizePeerEndpoint(peer) else {
            throw LANPoolSyncError.invalidPeerEndpoint(peer)
        }

        let response = try await client.httpGetPlainText(
            host: normalized.host,
            port: normalized.port,
            path: "/pool.json",
            timeoutMs: timeoutMs,
            interface: interface
        )

        guard response.header.statusCode == 200 else {
            throw LANPoolSyncError.unexpectedHTTPStatus(response.header.statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode([PoolEntry].self, from: Data(response.body.utf8))
        } catch {
            throw LANPoolSyncError.invalidPoolPayload("\(error)")
        }
    }

    /// Syncs from all configured LAN peers and merges their pools into `poolStore`.
    /// Offline or unreachable peers are recorded as failed results without aborting other peers.
    public func syncAll(
        peers: [String],
        poolStore: IPPoolStore,
        preferredInterfaceName: String? = nil,
        timeoutMs: Int = 5000
    ) async -> PeerSyncBatchResult {
        var seen = Set<String>()
        let uniquePeers = peers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        guard !uniquePeers.isEmpty else {
            let finalCount = await poolStore.count()
            return PeerSyncBatchResult(
                results: [],
                totalSummary: PeerMergeSummary(finalCount: finalCount)
            )
        }

        guard let resolved = await InterfaceDetector.resolveNWInterface(preferredName: preferredInterfaceName) else {
            let finalCount = await poolStore.count()
            let failed = uniquePeers.map { peer in
                PeerSyncResult(
                    peer: peer,
                    success: false,
                    summary: nil,
                    errorMessage: LANPoolSyncError.noPhysicalInterface.description
                )
            }
            return PeerSyncBatchResult(
                results: failed,
                totalSummary: PeerMergeSummary(finalCount: finalCount)
            )
        }

        let interface = resolved.interface
        let fetched: [(index: Int, peer: String, result: Result<[PoolEntry], Error>)] = await withTaskGroup(
            of: (Int, String, Result<[PoolEntry], Error>).self
        ) { group in
            for (index, peer) in uniquePeers.enumerated() {
                group.addTask {
                    do {
                        let entries = try await self.fetchPool(from: peer, interface: interface, timeoutMs: timeoutMs)
                        return (index, peer, .success(entries))
                    } catch {
                        return (index, peer, .failure(error))
                    }
                }
            }

            var collected: [(Int, String, Result<[PoolEntry], Error>)] = []
            collected.reserveCapacity(uniquePeers.count)
            for await item in group {
                collected.append(item)
            }
            return collected.sorted { $0.0 < $1.0 }
        }

        var peerResults: [PeerSyncResult] = []
        peerResults.reserveCapacity(fetched.count)

        var totalReceived = 0
        var totalAdded = 0
        var totalUpdated = 0
        var totalSkipped = 0
        var totalEvicted = 0

        for (_, peer, result) in fetched {
            switch result {
            case .success(let remoteEntries):
                do {
                    let summary = try await poolStore.mergeFromPeer(remoteEntries, persist: true)
                    totalReceived += summary.receivedCount
                    totalAdded += summary.addedCount
                    totalUpdated += summary.updatedCount
                    totalSkipped += summary.skippedOlderCount
                    totalEvicted += summary.evictedCount
                    peerResults.append(PeerSyncResult(peer: peer, success: true, summary: summary))
                } catch {
                    peerResults.append(
                        PeerSyncResult(peer: peer, success: false, summary: nil, errorMessage: "\(error)")
                    )
                }
            case .failure(let error):
                peerResults.append(
                    PeerSyncResult(peer: peer, success: false, summary: nil, errorMessage: "\(error)")
                )
            }
        }

        let finalCount = await poolStore.count()
        let totalSummary = PeerMergeSummary(
            receivedCount: totalReceived,
            addedCount: totalAdded,
            updatedCount: totalUpdated,
            skippedOlderCount: totalSkipped,
            evictedCount: totalEvicted,
            finalCount: finalCount
        )

        return PeerSyncBatchResult(results: peerResults, totalSummary: totalSummary)
    }
}
