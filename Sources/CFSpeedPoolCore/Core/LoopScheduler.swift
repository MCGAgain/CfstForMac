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
    private var manualReverifyTask: Task<Void, Never>?
    private var loopGeneration: UInt64 = 0
    private var isRunning = false
    private var isManualReverifying = false
    private var exploreRoundsSinceReverify = 0
    private var pendingImmediateReverify = false
    private var manualReverifyQueue: [String] = []
    private var manualReverifyTotal = 0
    private var manualReverifyCompleted = 0
    private var autoReverifyQueue: [String] = []
    private var autoReverifyTotal = 0
    private var autoReverifyCompleted = 0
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

    public func isManualReverifyActive() -> Bool {
        isManualReverifying || !manualReverifyQueue.isEmpty
    }

    public func updateConfig(_ newConfig: AppConfig) {
        config = newConfig
    }

    public func updateSourceManager(_ newSourceManager: IPSourceManager) {
        sourceManager = newSourceManager
    }

    /// Validates mode-specific prerequisites before starting a round. Returns `nil` if valid.
    public static func validatePrerequisites(for config: AppConfig) -> String? {
        switch config.benchmarkMode {
        case .directHTTP:
            guard let url = URL(string: config.testURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.host != nil else {
                return "测速 URL 格式无效，请在设置中填写完整的 https:// 地址"
            }
            return nil

        case .vlessProxy:
            do {
                _ = try VLESSConfig.parse(config.vlessShareURI)
            } catch {
                return "\(error)"
            }
            guard XrayProxyTester.resolveXrayBinaryPath(customPath: config.xrayBinaryPath) != nil else {
                return XrayProxyError.xrayBinaryNotFound.description
            }
            guard let delayURL = URL(string: config.proxyDelayURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  delayURL.host != nil else {
                return "真连接延迟 URL 无效，请在设置中检查"
            }
            guard let dlURL = URL(string: config.proxyDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  dlURL.host != nil else {
                return "代理下载测速 URL 无效，请在设置中检查"
            }
            return nil
        }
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
        if isManualReverifying {
            cancelManualReverifyInternal()
        }

        if let prerequisiteError = Self.validatePrerequisites(for: config) {
            snapshot.statusNote = nil
            updatePhase(.error(message: prerequisiteError))
            return
        }

        isRunning = true
        snapshot.sessionRoundsCompleted = 0
        snapshot.statusNote = nil
        loopGeneration &+= 1
        let generation = loopGeneration
        activityGuard.begin(reason: "CFSpeedPool active speed test")

        loopTask = Task { [weak self] in
            await self?.runMainLoop(generation: generation)
        }
    }

    public func pause() {
        let wasManual = isManualReverifying
        isRunning = false
        isManualReverifying = false
        loopGeneration &+= 1
        loopTask?.cancel()
        loopTask = nil
        manualReverifyTask?.cancel()
        manualReverifyTask = nil
        clearManualReverifyQueue()
        clearAutoReverifyQueue()
        snapshot.isReverifyRound = false
        snapshot.isManualReverify = false
        snapshot.reverifyRemainingCount = 0
        activityGuard.end()
        updatePhase(wasManual ? .idle : .paused)
    }

    public func stop() async {
        isRunning = false
        isManualReverifying = false
        loopGeneration &+= 1
        let taskToWait = loopTask
        let manualToWait = manualReverifyTask
        loopTask?.cancel()
        loopTask = nil
        manualReverifyTask?.cancel()
        manualReverifyTask = nil
        clearManualReverifyQueue()
        clearAutoReverifyQueue()
        await taskToWait?.value
        await manualToWait?.value
        activityGuard.end()
        try? await poolStore.save()
        snapshot.rateLimitWarning = nil
        snapshot.isReverifyRound = false
        snapshot.isManualReverify = false
        snapshot.reverifyRemainingCount = 0
        snapshot.statusNote = nil
        updatePhase(.idle)
    }

    // MARK: - Manual Reverify Triggers

    /// Triggers a full-pool batched reverify: every IP currently in the pool (ordered oldest-first)
    /// is reverified in batches of `config.reverifyBatchSize`, separated by `config.roundCooldownSec`.
    public func triggerReverifyNow() async {
        if let prerequisiteError = Self.validatePrerequisites(for: config) {
            updatePhase(.error(message: prerequisiteError))
            return
        }

        let allIPs = await poolStore.allEntriesOldestFirst().map(\.ip)
        guard !allIPs.isEmpty else { return }

        if isRunning {
            guard manualReverifyQueue.isEmpty else { return }
            manualReverifyQueue = allIPs
            manualReverifyTotal = allIPs.count
            manualReverifyCompleted = 0
            pendingImmediateReverify = true
            snapshot.isManualReverify = true
            snapshot.reverifyRemainingCount = allIPs.count
            snapshot.statusNote = "已预约全池复测（共 \(allIPs.count) 个 IP，每批 \(max(1, config.reverifyBatchSize)) 个）"
            snapshot.updatedAt = Date()
            emitProgress()
            return
        }

        guard !isManualReverifying else { return }
        isManualReverifying = true
        loopGeneration &+= 1
        let generation = loopGeneration
        snapshot.statusNote = nil
        activityGuard.begin(reason: "CFSpeedPool full-pool manual reverify")

        let task: Task<Void, Never> = Task { [weak self] in
            await self?.runStandaloneFullPoolReverify(initialIPs: allIPs, generation: generation)
        }
        manualReverifyTask = task
        await task.value
    }

    private func cancelManualReverifyInternal() {
        isManualReverifying = false
        manualReverifyTask?.cancel()
        manualReverifyTask = nil
        clearManualReverifyQueue()
        snapshot.isReverifyRound = false
        snapshot.isManualReverify = false
        snapshot.reverifyRemainingCount = 0
    }

    private func clearManualReverifyQueue() {
        pendingImmediateReverify = false
        manualReverifyQueue.removeAll()
        manualReverifyTotal = 0
        manualReverifyCompleted = 0
    }

    private func clearAutoReverifyQueue() {
        autoReverifyQueue.removeAll()
        autoReverifyTotal = 0
        autoReverifyCompleted = 0
    }

    private func runStandaloneFullPoolReverify(initialIPs: [String], generation: UInt64) async {
        defer {
            if generation == loopGeneration {
                isManualReverifying = false
                manualReverifyTask = nil
                snapshot.isReverifyRound = false
                snapshot.isManualReverify = false
                snapshot.reverifyRemainingCount = 0
                activityGuard.end()
            }
        }

        guard !Task.isCancelled, generation == loopGeneration, isManualReverifying else { return }
        _ = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)

        guard let (nwInterface, info) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
            guard !Task.isCancelled, generation == loopGeneration else { return }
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
        guard !Task.isCancelled, generation == loopGeneration, isManualReverifying else { return }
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

        let batchSize = max(1, config.reverifyBatchSize)
        var remainingQueue = initialIPs
        let totalCount = initialIPs.count
        var completedCount = 0

        snapshot.isReverifyRound = true
        snapshot.isManualReverify = true
        snapshot.reverifyRemainingCount = totalCount
        emitProgress()

        while !remainingQueue.isEmpty && !Task.isCancelled && generation == loopGeneration && isManualReverifying {
            guard let (batchInterface, _) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
                snapshot.directStatus = .failed(message: "物理网卡不可用")
                updatePhase(.error(message: "物理网卡不可用"))
                return
            }

            let batchIPs = Array(remainingQueue.prefix(batchSize))
            remainingQueue.removeFirst(min(batchSize, remainingQueue.count))

            let batchEntries = await poolStore.entries(forIPs: batchIPs)
            let skippedRemoved = batchIPs.count - batchEntries.count
            completedCount += skippedRemoved

            for entry in batchEntries {
                if Task.isCancelled || generation != loopGeneration || !isManualReverifying { break }
                completedCount += 1
                snapshot.reverifyRemainingCount = max(0, totalCount - completedCount + 1)
                updatePhase(.reverifying(currentIP: entry.ip, completed: completedCount, total: totalCount))

                switch await engine.reverifySingleWithOutcome(
                    ip: entry.ip,
                    port: entry.port,
                    config: config,
                    interface: batchInterface
                ) {
                case .succeeded(let result):
                    if snapshot.rateLimitWarning != nil {
                        snapshot.rateLimitWarning = nil
                        snapshot.updatedAt = Date()
                        emitProgress()
                    }
                    try? await poolStore.merge([result], persist: true)
                case .ipFailed:
                    if !Task.isCancelled {
                        try? await poolStore.recordReverifyFailure(ip: entry.ip, persist: true)
                    }
                case .environmentFailed(let msg):
                    // Do not penalize/evict healthy pool IPs when Xray/config itself fails.
                    updatePhase(.error(message: msg))
                    return
                }
            }

            if Task.isCancelled || generation != loopGeneration || !isManualReverifying { break }

            if config.lanAutoSyncAfterRound && !config.lanSyncPeers.isEmpty {
                _ = await lanSyncService.syncAll(
                    peers: config.lanSyncPeers,
                    poolStore: poolStore,
                    preferredInterfaceName: config.selectedInterfaceName
                )
            }

            snapshot.lastRoundCompletedAt = Date()
            snapshot.reverifyRemainingCount = remainingQueue.count
            emitProgress()

            if !remainingQueue.isEmpty {
                let cooldown = max(0, config.roundCooldownSec)
                if cooldown > 0 {
                    for remaining in stride(from: cooldown, through: 1, by: -1) {
                        if Task.isCancelled || generation != loopGeneration || !isManualReverifying {
                            break
                        }
                        updatePhase(.coolingDown(remainingSeconds: remaining))
                        do {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                        } catch {
                            break
                        }
                    }
                }
            }
        }

        guard !Task.isCancelled, generation == loopGeneration, isManualReverifying else { return }
        snapshot.isReverifyRound = false
        snapshot.reverifyRemainingCount = 0
        snapshot.statusNote = "全池复测完成（共 \(totalCount) 个 IP）"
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

        switch await engine.reverifySingleWithOutcome(
            ip: ip,
            port: port,
            config: config,
            interface: nwInterface
        ) {
        case .succeeded(let result):
            try? await poolStore.merge([result], persist: true)
            return result
        case .ipFailed:
            if !Task.isCancelled {
                try? await poolStore.recordReverifyFailure(ip: ip, persist: true)
            }
            return nil
        case .environmentFailed(let msg):
            snapshot.rateLimitWarning = msg
            snapshot.updatedAt = Date()
            emitProgress()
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
            if let prerequisiteError = Self.validatePrerequisites(for: config) {
                isRunning = false
                updatePhase(.error(message: prerequisiteError))
                return
            }

            guard let (roundInterface, _) = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) else {
                guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
                snapshot.directStatus = .failed(message: "物理网卡不可用")
                isRunning = false
                updatePhase(.error(message: "物理网卡不可用"))
                return
            }

            guard !Task.isCancelled, generation == loopGeneration, isRunning else { return }
            snapshot.roundNumber += 1
            snapshot.statusNote = nil

            let hasManualQueue = !manualReverifyQueue.isEmpty
            let isManualReverify = pendingImmediateReverify || hasManualQueue
            let hasAutoQueue = !autoReverifyQueue.isEmpty
            let shouldReverify: Bool
            if isManualReverify || hasAutoQueue {
                shouldReverify = true
            } else {
                shouldReverify = await shouldTriggerReverify(
                    isManual: false,
                    exploreRoundsSinceReverify: exploreRoundsSinceReverify
                )
            }

            if shouldReverify {
                pendingImmediateReverify = false
                snapshot.isReverifyRound = true

                if !manualReverifyQueue.isEmpty {
                    snapshot.isManualReverify = true
                    if let fatalErr = await runManualReverifyBatch(interface: roundInterface, generation: generation) {
                        isRunning = false
                        clearManualReverifyQueue()
                        snapshot.isReverifyRound = false
                        snapshot.isManualReverify = false
                        snapshot.reverifyRemainingCount = 0
                        if generation == loopGeneration {
                            updatePhase(.error(message: fatalErr))
                        }
                        return
                    }
                    if manualReverifyQueue.isEmpty {
                        exploreRoundsSinceReverify = 0
                        manualReverifyTotal = 0
                        manualReverifyCompleted = 0
                        snapshot.isManualReverify = false
                        snapshot.reverifyRemainingCount = 0
                        snapshot.statusNote = "全池复测已完成"
                    }
                } else {
                    snapshot.isManualReverify = false
                    if let fatalErr = await runAutoStaleReverifyBatch(interface: roundInterface, generation: generation) {
                        isRunning = false
                        clearAutoReverifyQueue()
                        snapshot.isReverifyRound = false
                        snapshot.reverifyRemainingCount = 0
                        if generation == loopGeneration {
                            updatePhase(.error(message: fatalErr))
                        }
                        return
                    }
                    if autoReverifyQueue.isEmpty {
                        exploreRoundsSinceReverify = 0
                        autoReverifyTotal = 0
                        autoReverifyCompleted = 0
                        snapshot.reverifyRemainingCount = 0
                    } else {
                        snapshot.reverifyRemainingCount = autoReverifyQueue.count
                    }
                }
            } else {
                snapshot.isReverifyRound = false
                snapshot.isManualReverify = false
                snapshot.reverifyRemainingCount = 0
                await runExploreRound(interface: roundInterface, generation: generation)
                exploreRoundsSinceReverify += 1
                snapshot.sessionRoundsCompleted += 1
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

            // Auto-pause guardrail: only pauses after reaching maxAutoRounds explore rounds
            // AND once any in-flight manual or auto reverify queue has completely drained.
            if config.maxAutoRounds > 0
                && snapshot.sessionRoundsCompleted >= config.maxAutoRounds
                && manualReverifyQueue.isEmpty
                && autoReverifyQueue.isEmpty {
                isRunning = false
                snapshot.isReverifyRound = false
                snapshot.isManualReverify = false
                snapshot.reverifyRemainingCount = 0
                snapshot.statusNote = "已达到自动暂停轮数上限（\(config.maxAutoRounds) 轮）"
                updatePhase(.paused)
                break
            }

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
            },
            onProxyError: { [weak self] message in
                Task { await self?.recordProxyWarning(message: message, generation: generation) }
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

    /// Snapshots all stale IPs into `autoReverifyQueue` if it is currently empty, then pops one batch.
    internal func popNextAutoReverifyBatch(now: Date = Date()) async -> [PoolEntry] {
        if autoReverifyQueue.isEmpty {
            let staleIPs = await poolStore.allEntriesOldestFirst(now: now, onlyOlderThanStaleHours: true).map(\.ip)
            guard !staleIPs.isEmpty else { return [] }
            autoReverifyQueue = staleIPs
            autoReverifyTotal = staleIPs.count
            autoReverifyCompleted = 0
        }
        let batchSize = max(1, config.reverifyBatchSize)
        let batchIPs = Array(autoReverifyQueue.prefix(batchSize))
        autoReverifyQueue.removeFirst(min(batchSize, autoReverifyQueue.count))

        let batchEntries = await poolStore.entries(forIPs: batchIPs)
        let skippedRemoved = batchIPs.count - batchEntries.count
        autoReverifyCompleted += skippedRemoved
        return batchEntries
    }

    internal func autoReverifyQueueRemainingCount() -> Int {
        autoReverifyQueue.count
    }

    private func runManualReverifyBatch(interface: NWInterface, generation: UInt64) async -> String? {
        let batchSize = max(1, config.reverifyBatchSize)
        let batchIPs = Array(manualReverifyQueue.prefix(batchSize))
        manualReverifyQueue.removeFirst(min(batchSize, manualReverifyQueue.count))

        let batchEntries = await poolStore.entries(forIPs: batchIPs)
        let skippedRemoved = batchIPs.count - batchEntries.count
        manualReverifyCompleted += skippedRemoved

        let total = max(manualReverifyTotal, manualReverifyCompleted + batchEntries.count + manualReverifyQueue.count)

        for entry in batchEntries {
            if Task.isCancelled || generation != loopGeneration || !isRunning { break }
            manualReverifyCompleted += 1
            snapshot.reverifyRemainingCount = max(0, total - manualReverifyCompleted + 1)
            updatePhaseIfCurrent(
                .reverifying(currentIP: entry.ip, completed: manualReverifyCompleted, total: total),
                generation: generation
            )

            switch await engine.reverifySingleWithOutcome(
                ip: entry.ip,
                port: entry.port,
                config: config,
                interface: interface
            ) {
            case .succeeded(let result):
                if snapshot.rateLimitWarning != nil {
                    snapshot.rateLimitWarning = nil
                    snapshot.updatedAt = Date()
                    emitProgress()
                }
                try? await poolStore.merge([result], persist: true)
            case .ipFailed:
                if !Task.isCancelled {
                    try? await poolStore.recordReverifyFailure(ip: entry.ip, persist: true)
                }
            case .environmentFailed(let msg):
                return msg
            }
        }

        snapshot.reverifyRemainingCount = manualReverifyQueue.count
        return nil
    }

    private func runAutoStaleReverifyBatch(interface: NWInterface, generation: UInt64) async -> String? {
        let batchEntries = await popNextAutoReverifyBatch()
        guard !batchEntries.isEmpty else {
            return nil
        }

        let total = max(autoReverifyTotal, autoReverifyCompleted + batchEntries.count + autoReverifyQueue.count)

        for entry in batchEntries {
            if Task.isCancelled || generation != loopGeneration || !isRunning { break }
            autoReverifyCompleted += 1
            snapshot.reverifyRemainingCount = max(0, total - autoReverifyCompleted + 1)
            updatePhaseIfCurrent(
                .reverifying(currentIP: entry.ip, completed: autoReverifyCompleted, total: total),
                generation: generation
            )

            switch await engine.reverifySingleWithOutcome(
                ip: entry.ip,
                port: entry.port,
                config: config,
                interface: interface
            ) {
            case .succeeded(let result):
                if snapshot.rateLimitWarning != nil {
                    snapshot.rateLimitWarning = nil
                    snapshot.updatedAt = Date()
                    emitProgress()
                }
                try? await poolStore.merge([result], persist: true)
            case .ipFailed:
                if !Task.isCancelled {
                    try? await poolStore.recordReverifyFailure(ip: entry.ip, persist: true)
                }
            case .environmentFailed(let msg):
                return msg
            }
        }

        snapshot.reverifyRemainingCount = autoReverifyQueue.count
        return nil
    }

    // MARK: - Helpers

    private func recordProxyWarning(message: String, generation: UInt64) {
        guard generation == loopGeneration, isRunning else { return }
        snapshot.rateLimitWarning = message
        snapshot.updatedAt = Date()
        emitProgress()
    }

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
