import Foundation
import Network

/// Thread-safe RAII wrapper for `ProcessInfo.beginActivity` / `endActivity` (anti-App-Nap).
private final class ActivityGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    func begin(reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: reason
        )
    }

    func end() {
        lock.lock()
        let active = token
        token = nil
        lock.unlock()
        if let active {
            ProcessInfo.processInfo.endActivity(active)
        }
    }

    deinit {
        end()
    }
}

public actor LoopScheduler {
    private let poolStore: IPPoolStore
    private let engine: SpeedTestEngine
    private let directCheckService: DirectCheckService
    private let lanSyncService: LANPoolSyncService
    private var sourceManager: IPSourceManager
    private var config: AppConfig

    private var snapshot = TestProgressSnapshot()
    private var loopTask: Task<Void, Never>?
    private var loopGeneration: UInt64 = 0
    private var isRunning = false
    private var exploreRoundsSinceReverify = 0
    private var pendingImmediateReverify = false
    private var onProgress: (@Sendable (TestProgressSnapshot) -> Void)?
    private let activityGuard = ActivityGuard()

    public init(
        poolStore: IPPoolStore,
        engine: SpeedTestEngine = SpeedTestEngine(),
        directCheckService: DirectCheckService = DirectCheckService(),
        lanSyncService: LANPoolSyncService = LANPoolSyncService(),
        sourceManager: IPSourceManager = IPSourceManager(),
        config: AppConfig = AppConfig()
    ) {
        self.poolStore = poolStore
        self.engine = engine
        self.directCheckService = directCheckService
        self.lanSyncService = lanSyncService
        self.sourceManager = sourceManager
        self.config = config
    }

    deinit {
        activityGuard.end()
    }

    // MARK: - Configuration & State Observation

    public func setProgressHandler(_ handler: (@Sendable (TestProgressSnapshot) -> Void)?) {
        self.onProgress = handler
        handler?(snapshot)
    }

    public func currentSnapshot() -> TestProgressSnapshot {
        snapshot
    }

    public func isLoopRunning() -> Bool {
        isRunning
    }

    public func updateConfig(_ newConfig: AppConfig) {
        config = newConfig
    }

    public func updateSourceManager(_ newSourceManager: IPSourceManager) {
        sourceManager = newSourceManager
    }

    // MARK: - Direct Check

    @discardableResult
    public func runDirectCheckOnly() async -> DirectCheckStatus {
        snapshot.directStatus = .checking
        snapshot.updatedAt = Date()
        emitProgress()

        let status = await directCheckService.checkDirect(config: config)
        snapshot.directStatus = status
        snapshot.updatedAt = Date()
        emitProgress()
        return status
    }

    // MARK: - Loop Lifecycle

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        loopGeneration &+= 1
        let generation = loopGeneration
        activityGuard.begin(reason: "CFSpeedPool active speed test")

        loopTask = Task { [weak self] in
            await self?.runMainLoop(generation: generation)
        }
    }

    public func pause() {
        isRunning = false
        loopGeneration &+= 1
        loopTask?.cancel()
        loopTask = nil
        activityGuard.end()
        updatePhase(.paused)
    }

    public func stop() async {
        isRunning = false
        loopGeneration &+= 1
        let taskToWait = loopTask
        loopTask?.cancel()
        loopTask = nil
        await taskToWait?.value
        activityGuard.end()
        try? await poolStore.save()
        snapshot.rateLimitWarning = nil
        updatePhase(.idle)
    }

    // MARK: - Manual Reverify Triggers

    public func triggerReverifyNow() async {
        if isRunning {
            pendingImmediateReverify = true
            return
        }

        // Run a standalone reverify round when loop is idle/paused
        activityGuard.begin(reason: "CFSpeedPool manual reverify")
        defer { activityGuard.end() }

        _ = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)
        guard let (nwInterface, info) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
            snapshot.directStatus = .failed(message: "未检测到可用的物理网卡")
            updatePhase(.error(message: "未检测到可用的物理网卡"))
            return
        }

        updatePhase(.checkingDirect)
        let directStatus = await directCheckService.checkDirect(
            config: config,
            interface: nwInterface,
            interfaceName: info.name
        )
        guard !Task.isCancelled else { return }
        snapshot.directStatus = directStatus
        emitProgress()

        switch directStatus {
        case .direct:
            break
        case .proxySuspected:
            if config.checkDirectBeforeTest {
                updatePhase(.paused)
                return
            }
        case .failed(let message):
            updatePhase(.error(message: message))
            return
        case .unchecked, .checking:
            break
        }

        snapshot.isReverifyRound = true
        await runReverifyRound(interface: nwInterface, isManual: true)
        snapshot.isReverifyRound = false
        snapshot.lastRoundCompletedAt = Date()
        updatePhase(.idle)
    }

    @discardableResult
    public func reverifySingleIP(ip: String) async -> DownloadResult? {
        _ = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)
        guard let (nwInterface, _) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
            return nil
        }

        let existing = await poolStore.entry(for: ip)
        let port = existing?.port ?? config.port

        if let result = await engine.reverifySingle(
            ip: ip,
            port: port,
            config: config,
            interface: nwInterface
        ) {
            try? await poolStore.merge([result], persist: true)
            return result
        } else if !Task.isCancelled {
            try? await poolStore.recordReverifyFailure(ip: ip, persist: true)
            return nil
        } else {
            return nil
        }
    }

    // MARK: - Main Loop Implementation

    private func runMainLoop(generation: UInt64) async {
        defer {
            if generation == loopGeneration {
                activityGuard.end()
            }
        }

        guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
        _ = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)

        // Pre-flight interface resolution & direct check
        updatePhaseIfCurrent(.checkingDirect, generation: generation)
        snapshot.directStatus = .checking
        emitProgress()

        guard let (nwInterface, info) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
            guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
            snapshot.directStatus = .failed(message: "未检测到可用的物理网卡")
            isRunning = false
            updatePhase(.error(message: "未检测到可用的物理网卡"))
            return
        }

        guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }

        let directStatus = await directCheckService.checkDirect(
            config: config,
            interface: nwInterface,
            interfaceName: info.name
        )
        guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }

        snapshot.directStatus = directStatus
        emitProgress()

        switch directStatus {
        case .direct:
            break
        case .proxySuspected:
            if config.checkDirectBeforeTest {
                isRunning = false
                updatePhase(.paused)
                return
            }
        case .failed(let message):
            isRunning = false
            updatePhase(.error(message: message))
            return
        case .unchecked, .checking:
            break
        }

        while !Task.isCancelled && isRunning && generation == loopGeneration {
            guard let (roundInterface, _) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
                guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
                snapshot.directStatus = .failed(message: "物理网卡不可用")
                isRunning = false
                updatePhase(.error(message: "物理网卡不可用"))
                return
            }

            guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
            snapshot.roundNumber += 1

            let isManualReverify = pendingImmediateReverify
            let shouldReverify = await shouldTriggerReverify(
                isManual: isManualReverify,
                exploreRoundsSinceReverify: exploreRoundsSinceReverify
            )

            if shouldReverify {
                pendingImmediateReverify = false
                exploreRoundsSinceReverify = 0
                snapshot.isReverifyRound = true
                await runReverifyRound(interface: roundInterface, isManual: isManualReverify, generation: generation)
            } else {
                snapshot.isReverifyRound = false
                await runExploreRound(interface: roundInterface, generation: generation)
                exploreRoundsSinceReverify += 1
            }

            if Task.isCancelled || !isRunning || generation != loopGeneration { break }

            if config.lanAutoSyncAfterRound && !config.lanSyncPeers.isEmpty {
                _ = await lanSyncService.syncAll(
                    peers: config.lanSyncPeers,
                    poolStore: poolStore,
                    preferredInterfaceName: config.selectedInterfaceName
                )
            }

            if Task.isCancelled || !isRunning || generation != loopGeneration { break }

            snapshot.lastRoundCompletedAt = Date()
            emitProgress()

            // Cooldown countdown
            let cooldown = max(0, config.roundCooldownSec)
            if cooldown > 0 {
                for remaining in stride(from: cooldown, through: 1, by: -1) {
                    if Task.isCancelled || !isRunning || generation != loopGeneration || pendingImmediateReverify {
                        break
                    }
                    updatePhaseIfCurrent(.coolingDown(remainingSeconds: remaining), generation: generation)
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        break
                    }
                }
            }
        }
    }

    private func runExploreRound(interface: NWInterface, generation: UInt64) async {
        updatePhaseIfCurrent(.sampling, generation: generation)
        let candidates: [String]
        do {
            let cap = config.maxSamplePerRound > 0 ? config.maxSamplePerRound : nil
            candidates = try sourceManager.generateCandidates(maxSamplePerRound: cap)
        } catch {
            updatePhaseIfCurrent(.error(message: "生成抽样 IP 失败: \(error)"), generation: generation)
            return
        }

        guard !candidates.isEmpty, !Task.isCancelled, generation == loopGeneration, isRunning else { return }

        updatePhaseIfCurrent(.probing(completed: 0, total: candidates.count), generation: generation)
        let topProbes = await engine.runStage1Probes(
            ips: candidates,
            config: config,
            interface: interface
        ) { [weak self] completed, total in
            Task { await self?.updatePhaseIfCurrent(.probing(completed: completed, total: total), generation: generation) }
        }

        guard !topProbes.isEmpty, !Task.isCancelled, generation == loopGeneration, isRunning else { return }

        let downloads = await engine.runStage2Downloads(
            candidates: topProbes,
            config: config,
            interface: interface,
            onRateLimited: { [weak self] code in
                Task { await self?.recordRateLimitWarning(statusCode: code, generation: generation) }
            }
        ) { [weak self] currentIP, completed, total in
            Task { await self?.updatePhaseIfCurrent(.downloading(currentIP: currentIP, completed: completed, total: total), generation: generation) }
        }

        if !downloads.isEmpty && !Task.isCancelled && generation == loopGeneration {
            if snapshot.rateLimitWarning != nil {
                snapshot.rateLimitWarning = nil
                snapshot.updatedAt = Date()
                emitProgress()
            }
            try? await poolStore.merge(downloads, persist: true)
        }
    }

    internal func shouldTriggerReverify(
        isManual: Bool,
        exploreRoundsSinceReverify: Int,
        now: Date = Date()
    ) async -> Bool {
        if isManual {
            return true
        }
        guard config.reverifyEveryNRounds > 0,
              exploreRoundsSinceReverify >= config.reverifyEveryNRounds
        else {
            return false
        }
        let poolCount = await poolStore.count()
        guard poolCount > 0 else { return false }
        let stale = await poolStore.pickStaleEntries(
            batchSize: config.reverifyBatchSize,
            now: now,
            onlyOlderThanStaleHours: true
        )
        return !stale.isEmpty
    }

    private func runReverifyRound(interface: NWInterface, isManual: Bool, generation: UInt64? = nil) async {
        let staleEntries = await poolStore.pickStaleEntries(
            batchSize: config.reverifyBatchSize,
            onlyOlderThanStaleHours: !isManual
        )
        guard !staleEntries.isEmpty else { return }

        let total = staleEntries.count
        for (index, entry) in staleEntries.enumerated() {
            if Task.isCancelled { break }
            if let generation, (generation != loopGeneration || !isRunning) { break }

            if let generation {
                updatePhaseIfCurrent(.reverifying(currentIP: entry.ip, completed: index + 1, total: total), generation: generation)
            } else {
                updatePhase(.reverifying(currentIP: entry.ip, completed: index + 1, total: total))
            }

            if let result = await engine.reverifySingle(
                ip: entry.ip,
                port: entry.port,
                config: config,
                interface: interface
            ) {
                if snapshot.rateLimitWarning != nil {
                    snapshot.rateLimitWarning = nil
                    snapshot.updatedAt = Date()
                    emitProgress()
                }
                try? await poolStore.merge([result], persist: true)
            } else if !Task.isCancelled {
                try? await poolStore.recordReverifyFailure(ip: entry.ip, persist: true)
            }
        }
    }

    // MARK: - Helpers

    private func recordRateLimitWarning(statusCode: Int, generation: UInt64) {
        guard generation == loopGeneration, isRunning else { return }
        snapshot.rateLimitWarning = "测速源返回 HTTP \(statusCode) 限流，建议在设置中更换自建测速 URL 或调大轮次冷却时间"
        snapshot.updatedAt = Date()
        emitProgress()
    }

    private func updatePhaseIfCurrent(_ phase: LoopPhase, generation: UInt64) {
        guard generation == loopGeneration, isRunning else { return }
        updatePhase(phase)
    }

    private func updatePhase(_ phase: LoopPhase) {
        snapshot.phase = phase
        snapshot.updatedAt = Date()
        emitProgress()
    }

    private func emitProgress() {
        onProgress?(snapshot)
    }
}
