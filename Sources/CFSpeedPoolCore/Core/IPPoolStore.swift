import Foundation

public struct PeerMergeSummary: Sendable, Equatable {
    public let receivedCount: Int
    public let addedCount: Int
    public let updatedCount: Int
    public let skippedOlderCount: Int
    public let evictedCount: Int
    public let finalCount: Int

    public init(
        receivedCount: Int = 0,
        addedCount: Int = 0,
        updatedCount: Int = 0,
        skippedOlderCount: Int = 0,
        evictedCount: Int = 0,
        finalCount: Int = 0
    ) {
        self.receivedCount = receivedCount
        self.addedCount = addedCount
        self.updatedCount = updatedCount
        self.skippedOlderCount = skippedOlderCount
        self.evictedCount = evictedCount
        self.finalCount = finalCount
    }
}

public actor IPPoolStore {
    public static let emaNewWeight: Double = 0.65
    public static let emaOldWeight: Double = 0.35
    public static let maxConsecutiveFailuresBeforeEviction: Int = 3

    public static var defaultFileURL: URL {
        AppConfig.defaultDirectoryURL.appendingPathComponent("pool.json", isDirectory: false)
    }

    private let fileURL: URL
    private var config: AppConfig
    private var entries: [PoolEntry] = []

    public init(
        fileURL: URL = IPPoolStore.defaultFileURL,
        config: AppConfig = AppConfig()
    ) {
        self.fileURL = fileURL
        self.config = config
    }

    // MARK: - Queries

    public func allEntries() -> [PoolEntry] {
        entries
    }

    public func entry(for ip: String) -> PoolEntry? {
        entries.first { $0.ip == ip }
    }

    public func count() -> Int {
        entries.count
    }

    public func currentConfig() -> AppConfig {
        config
    }

    // MARK: - Persistence

    /// Loads entries from `fileURL` if it exists; does nothing if the file does not exist yet.
    public func load() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            entries = []
            return
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([PoolEntry].self, from: data)
        entries = decoded
        recomputeSortAndEnforceCapacity()
    }

    /// Atomically saves the current pool to `fileURL`.
    public func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try AtomicFileWriter.write(data, to: fileURL)
    }

    // MARK: - Mutations

    public func updateConfig(_ newConfig: AppConfig, persist: Bool = true) throws {
        config = newConfig
        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
    }

    /// Merges new download test results into the pool using EMA for existing IPs,
    /// recomputes scores, enforces capacity (protecting pinned entries), and optionally persists.
    public func merge(_ results: [DownloadResult], persist: Bool = true) throws {
        guard !results.isEmpty else { return }

        var byIP = Dictionary(uniqueKeysWithValues: entries.map { ($0.ip, $0) })

        for result in results {
            if var existing = byIP[result.ip] {
                existing.avgLatencyMs = Self.emaNewWeight * result.avgLatencyMs + Self.emaOldWeight * existing.avgLatencyMs
                existing.downloadSpeedMBps = Self.emaNewWeight * result.downloadSpeedMBps + Self.emaOldWeight * existing.downloadSpeedMBps
                existing.lossRate = result.lossRate
                existing.lastRawLatencyMs = result.avgLatencyMs
                existing.lastRawSpeedMBps = result.downloadSpeedMBps
                if !result.colo.isEmpty && result.colo != "N/A" {
                    existing.colo = result.colo
                }
                existing.port = result.port
                existing.consecutiveFailures = 0
                existing.testCount += 1
                existing.lastTestedAt = result.testedAt
                byIP[result.ip] = existing
            } else {
                let colo = result.colo.isEmpty ? "N/A" : result.colo
                let newEntry = PoolEntry(
                    ip: result.ip,
                    port: result.port,
                    colo: colo,
                    avgLatencyMs: result.avgLatencyMs,
                    downloadSpeedMBps: result.downloadSpeedMBps,
                    lossRate: result.lossRate,
                    lastRawLatencyMs: result.avgLatencyMs,
                    lastRawSpeedMBps: result.downloadSpeedMBps,
                    score: 0.0,
                    testCount: 1,
                    consecutiveFailures: 0,
                    firstSeenAt: result.testedAt,
                    lastTestedAt: result.testedAt,
                    isPinned: false
                )
                byIP[result.ip] = newEntry
            }
        }

        entries = Array(byIP.values)
        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
    }

    /// Merges pool entries received from a LAN peer:
    /// - New IPs are added with `isPinned = false` (never stealing local pin slots).
    /// - Existing IPs are EMA-fused only when `remote.lastTestedAt > local.lastTestedAt`.
    /// - Existing IPs with `remote.lastTestedAt <= local.lastTestedAt` are skipped for strict idempotency.
    /// - Recomputes scores and enforces `poolCapacity` (keeping all local pinned + top unpinned).
    @discardableResult
    public func mergeFromPeer(_ remoteEntries: [PoolEntry], persist: Bool = true) throws -> PeerMergeSummary {
        guard !remoteEntries.isEmpty else {
            return PeerMergeSummary(
                receivedCount: 0,
                addedCount: 0,
                updatedCount: 0,
                skippedOlderCount: 0,
                evictedCount: 0,
                finalCount: entries.count
            )
        }

        var byIP = Dictionary(uniqueKeysWithValues: entries.map { ($0.ip, $0) })
        var addedCount = 0
        var updatedCount = 0
        var skippedOlderCount = 0

        for remote in remoteEntries {
            if var local = byIP[remote.ip] {
                if remote.lastTestedAt > local.lastTestedAt {
                    local.avgLatencyMs = Self.emaNewWeight * remote.avgLatencyMs + Self.emaOldWeight * local.avgLatencyMs
                    local.downloadSpeedMBps = Self.emaNewWeight * remote.downloadSpeedMBps + Self.emaOldWeight * local.downloadSpeedMBps
                    local.lossRate = remote.lossRate
                    local.lastRawLatencyMs = remote.lastRawLatencyMs
                    local.lastRawSpeedMBps = remote.lastRawSpeedMBps
                    local.lastTestedAt = remote.lastTestedAt
                    local.testCount = max(local.testCount, remote.testCount) + 1
                    local.consecutiveFailures = 0
                    if !remote.colo.isEmpty && remote.colo != "N/A" {
                        local.colo = remote.colo
                    }
                    if remote.port > 0 {
                        local.port = remote.port
                    }
                    byIP[remote.ip] = local
                    updatedCount += 1
                } else {
                    skippedOlderCount += 1
                }
            } else {
                let colo = remote.colo.isEmpty ? "N/A" : remote.colo
                let newEntry = PoolEntry(
                    ip: remote.ip,
                    port: remote.port,
                    colo: colo,
                    avgLatencyMs: remote.avgLatencyMs,
                    downloadSpeedMBps: remote.downloadSpeedMBps,
                    lossRate: remote.lossRate,
                    lastRawLatencyMs: remote.lastRawLatencyMs,
                    lastRawSpeedMBps: remote.lastRawSpeedMBps,
                    score: 0.0,
                    testCount: remote.testCount,
                    consecutiveFailures: 0,
                    firstSeenAt: remote.firstSeenAt,
                    lastTestedAt: remote.lastTestedAt,
                    isPinned: false
                )
                byIP[remote.ip] = newEntry
                addedCount += 1
            }
        }

        entries = Array(byIP.values)
        let preEvictionCount = entries.count
        recomputeSortAndEnforceCapacity()
        let evictedCount = max(0, preEvictionCount - entries.count)

        if persist && (addedCount > 0 || updatedCount > 0 || evictedCount > 0) {
            try save()
        }

        return PeerMergeSummary(
            receivedCount: remoteEntries.count,
            addedCount: addedCount,
            updatedCount: updatedCount,
            skippedOlderCount: skippedOlderCount,
            evictedCount: evictedCount,
            finalCount: entries.count
        )
    }

    /// Records a reverify failure for an IP:
    /// increments `consecutiveFailures`, scales `downloadSpeedMBps` by 0.7,
    /// removes the entry if `consecutiveFailures >= 3` and `!isPinned`, then rescores and persists.
    public func recordReverifyFailure(
        ip: String,
        at date: Date = Date(),
        persist: Bool = true
    ) throws {
        guard let index = entries.firstIndex(where: { $0.ip == ip }) else { return }

        entries[index].consecutiveFailures += 1
        entries[index].downloadSpeedMBps *= 0.7
        entries[index].lastRawSpeedMBps = 0.0
        entries[index].lastTestedAt = date

        if entries[index].consecutiveFailures >= Self.maxConsecutiveFailuresBeforeEviction
            && !entries[index].isPinned
        {
            entries.remove(at: index)
        }

        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
    }

    /// Picks entries to reverify: ordered by oldest `lastTestedAt` first, up to `batchSize`.
    /// When `onlyOlderThanStaleHours` is true, filters strictly to entries older than `config.staleHours`.
    public func pickStaleEntries(
        batchSize: Int? = nil,
        now: Date = Date(),
        onlyOlderThanStaleHours: Bool = false
    ) -> [PoolEntry] {
        let limit = max(0, batchSize ?? config.reverifyBatchSize)
        guard limit > 0, !entries.isEmpty else { return [] }

        let staleSeconds = max(0.0, config.staleHours) * 3600.0
        let candidates: [PoolEntry]
        if onlyOlderThanStaleHours {
            candidates = entries.filter { now.timeIntervalSince($0.lastTestedAt) >= staleSeconds }
        } else {
            candidates = entries
        }

        let sortedOldestFirst = candidates.sorted { lhs, rhs in
            if lhs.lastTestedAt != rhs.lastTestedAt {
                return lhs.lastTestedAt < rhs.lastTestedAt
            }
            return lhs.ip < rhs.ip
        }

        return Array(sortedOldestFirst.prefix(limit))
    }

    /// Returns all entries ordered oldest `lastTestedAt` first (optionally restricted to stale entries).
    public func allEntriesOldestFirst(
        now: Date = Date(),
        onlyOlderThanStaleHours: Bool = false
    ) -> [PoolEntry] {
        guard !entries.isEmpty else { return [] }
        let staleSeconds = max(0.0, config.staleHours) * 3600.0
        let candidates: [PoolEntry]
        if onlyOlderThanStaleHours {
            candidates = entries.filter { now.timeIntervalSince($0.lastTestedAt) >= staleSeconds }
        } else {
            candidates = entries
        }
        return candidates.sorted { lhs, rhs in
            if lhs.lastTestedAt != rhs.lastTestedAt {
                return lhs.lastTestedAt < rhs.lastTestedAt
            }
            return lhs.ip < rhs.ip
        }
    }

    /// Resolves a list of IPs against the current pool in the given order, omitting any that were removed.
    public func entries(forIPs ips: [String]) -> [PoolEntry] {
        guard !ips.isEmpty, !entries.isEmpty else { return [] }
        let byIP = Dictionary(uniqueKeysWithValues: entries.map { ($0.ip, $0) })
        return ips.compactMap { byIP[$0] }
    }

    /// Toggles pin state for `ip` and returns the new pin state (or `nil` if not found).
    @discardableResult
    public func togglePin(ip: String, persist: Bool = true) throws -> Bool? {
        guard let index = entries.firstIndex(where: { $0.ip == ip }) else { return nil }
        entries[index].isPinned.toggle()
        let newState = entries[index].isPinned
        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
        return newState
    }

    public func setPinned(_ pinned: Bool, for ip: String, persist: Bool = true) throws {
        guard let index = entries.firstIndex(where: { $0.ip == ip }) else { return }
        entries[index].isPinned = pinned
        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
    }

    public func remove(ip: String, persist: Bool = true) throws {
        let before = entries.count
        entries.removeAll { $0.ip == ip }
        guard entries.count != before else { return }
        recomputeSortAndEnforceCapacity()
        if persist {
            try save()
        }
    }

    public func clear(keepPinned: Bool = false, persist: Bool = true) throws {
        if keepPinned {
            entries.removeAll { !$0.isPinned }
            recomputeSortAndEnforceCapacity()
        } else {
            entries.removeAll()
        }
        if persist {
            try save()
        }
    }

    // MARK: - Export

    public func exportCSV(top limit: Int? = nil) -> String {
        let slice = limitedEntries(top: limit)
        let formatter = ISO8601DateFormatter()
        var lines: [String] = [
            "IP,Port,Score,DownloadSpeed(MB/s),AvgLatency(ms),LossRate,Colo,TestCount,Pinned,LastTestedAt"
        ]
        lines.reserveCapacity(slice.count + 1)

        for entry in slice {
            let row = [
                csvEscape(entry.ip),
                String(entry.port),
                String(format: "%.2f", entry.score),
                String(format: "%.2f", entry.downloadSpeedMBps),
                String(format: "%.2f", entry.avgLatencyMs),
                String(format: "%.4f", entry.lossRate),
                csvEscape(entry.colo),
                String(entry.testCount),
                entry.isPinned ? "true" : "false",
                formatter.string(from: entry.lastTestedAt)
            ].joined(separator: ",")
            lines.append(row)
        }

        return lines.joined(separator: "\n") + "\n"
    }

    public func exportTXT(top limit: Int? = nil, includePort: Bool = false) -> String {
        let slice = limitedEntries(top: limit)
        guard !slice.isEmpty else { return "" }
        let lines = slice.map { entry in
            includePort ? "\(entry.ip):\(entry.port)" : entry.ip
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func exportJSON(top limit: Int? = nil) throws -> Data {
        let slice = limitedEntries(top: limit)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(slice)
    }

    // MARK: - Internal Helpers

    private func limitedEntries(top limit: Int?) -> [PoolEntry] {
        if let limit, limit >= 0 {
            return Array(entries.prefix(limit))
        }
        return entries
    }

    private func recomputeSortAndEnforceCapacity() {
        let scored = PoolScorer.scoreAll(entries, config: config)
        let sorted = scored.sorted(by: Self.entryOrder)

        let pinned = sorted.filter(\.isPinned)
        let unpinned = sorted.filter { !$0.isPinned }
        let capacity = max(0, config.poolCapacity)
        let remainingSlots = max(0, capacity - pinned.count)

        let kept = pinned + unpinned.prefix(remainingSlots)
        entries = kept.sorted(by: Self.entryOrder)
    }

    private static func entryOrder(_ lhs: PoolEntry, _ rhs: PoolEntry) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned
        }
        if lhs.avgLatencyMs != rhs.avgLatencyMs {
            return lhs.avgLatencyMs < rhs.avgLatencyMs
        }
        if lhs.downloadSpeedMBps != rhs.downloadSpeedMBps {
            return lhs.downloadSpeedMBps > rhs.downloadSpeedMBps
        }
        return lhs.ip < rhs.ip
    }

    private func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }
}
