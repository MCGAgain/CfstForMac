import AppKit
import CFSpeedPoolCore
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
final class AppState {
    var config: AppConfig
    var entries: [PoolEntry] = []
    var progress: TestProgressSnapshot = TestProgressSnapshot()
    var directCheckStatus: DirectCheckStatus = .unchecked
    var availableInterfaces: [PhysicalInterface] = []
    var selectedEntryID: PoolEntry.ID?
    var searchText: String = ""
    var sortOrder: [KeyPathComparator<PoolEntry>] = [
        KeyPathComparator(\.score, order: .reverse)
    ]

    var isLoopRunning: Bool = false
    var isReverifyingManual: Bool = false
    var isTestingURL: Bool = false
    var testURLFeedback: String?
    var isTestingVLESSProxy: Bool = false
    var vlessTestFeedback: String?
    var detectedXrayInfo: XrayBinaryInfo?
    var isRefreshingOfficialIPs: Bool = false
    var officialIPRefreshFeedback: String?

    var useBuiltInDefaults: Bool = true
    var customCIDRText: String = ""
    var builtInCIDRCount: Int = 0
    var activeCIDRCount: Int = 0

    var lanShareAddress: String?
    var discoveredLANPeers: [DiscoveredLANPeer] = []
    var isDiscoveringLANPeers: Bool = false
    var isSyncingLANPeers: Bool = false
    var lanSyncFeedback: String?
    var lastPeerSyncBatchResult: PeerSyncBatchResult?
    var errorMessage: String?
    var statusToast: String?

    private let poolStore: IPPoolStore
    private let scheduler: LoopScheduler
    private let lanShareServer: LANShareServer
    private let lanSyncService = LANPoolSyncService()
    private let lanPeerBrowser = LANPeerBrowser()
    private let networkClient = BoundNetworkClient()
    private let xrayTester = XrayProxyTester()
    private var sourceManager: IPSourceManager
    private var toastTask: Task<Void, Never>?
    private var xrayDetectTask: Task<Void, Never>?
    private var xrayDetectGeneration: UInt64 = 0

    init() {
        let loadedConfig = (try? AppConfig.load()) ?? AppConfig()
        let initialSourceManager = IPSourceManager(useBuiltInDefaults: true)
        let initialPoolStore = IPPoolStore(config: loadedConfig)
        let initialScheduler = LoopScheduler(
            poolStore: initialPoolStore,
            sourceManager: initialSourceManager,
            config: loadedConfig
        )
        let initialLANShareServer = LANShareServer(poolStore: initialPoolStore)

        self.config = loadedConfig
        self.sourceManager = initialSourceManager
        self.poolStore = initialPoolStore
        self.scheduler = initialScheduler
        self.lanShareServer = initialLANShareServer

        if let defaultText = try? IPSourceManager.loadDefaultCIDRText() {
            self.builtInCIDRCount = CIDRParser.parseBlocks(from: defaultText).count
        }
        self.activeCIDRCount = (try? initialSourceManager.activeBlocks().count) ?? builtInCIDRCount

        TerminationCoordinator.shared.register(
            scheduler: initialScheduler,
            lanShareServer: initialLANShareServer,
            poolStore: initialPoolStore
        )

        Task { [weak self] in
            await self?.bootstrap()
        }
    }

    // MARK: - Derived Data

    var filteredAndSortedEntries: [PoolEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [PoolEntry]
        if query.isEmpty {
            filtered = entries
        } else {
            filtered = entries.filter { entry in
                entry.ip.lowercased().contains(query)
                    || entry.colo.lowercased().contains(query)
                    || ColoDirectory.displayLabel(for: entry.colo).lowercased().contains(query)
            }
        }
        return filtered.sorted(using: sortOrder)
    }

    var rankByIP: [String: Int] {
        var result: [String: Int] = [:]
        result.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            result[entry.ip] = index + 1
        }
        return result
    }

    var coloFilterText: String {
        get { config.coloFilter.joined(separator: ",") }
        set {
            let parsed = newValue
                .split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
                .filter { !$0.isEmpty }
            config.coloFilter = Array(NSOrderedSet(array: parsed)) as? [String] ?? parsed
            applyConfigChange()
        }
    }

    func isCountrySelected(_ countryCode: String) -> Bool {
        let normalized = countryCode.uppercased()
        return config.selectedCountries.contains { $0.uppercased() == normalized }
    }

    func isSubregionSelected(_ subregionID: String) -> Bool {
        let normalized = subregionID.lowercased()
        return config.selectedSubregions.contains { $0.lowercased() == normalized }
    }

    func toggleCountry(_ country: ColoCountry) {
        let code = country.code.uppercased()
        let countrySubregionIDs = Set(country.subregions.map { $0.id.lowercased() })

        if isCountrySelected(code) {
            config.selectedCountries.removeAll { $0.uppercased() == code }
            config.selectedSubregions.removeAll { countrySubregionIDs.contains($0.lowercased()) }
        } else {
            let wasEmpty = config.selectedCountries.isEmpty && config.selectedSubregions.isEmpty
            config.selectedCountries.append(code)

            if code == "US" && wasEmpty {
                if !isSubregionSelected("us-west") {
                    config.selectedSubregions.append("us-west")
                }
            } else {
                for subregion in country.subregions where !isSubregionSelected(subregion.id) {
                    config.selectedSubregions.append(subregion.id)
                }
            }
        }
        applyConfigChange()
    }

    func toggleSubregion(_ subregion: ColoSubregion, in country: ColoCountry) {
        let subID = subregion.id.lowercased()
        let code = country.code.uppercased()

        if isSubregionSelected(subID) {
            config.selectedSubregions.removeAll { $0.lowercased() == subID }
            let remainingForCountry = country.subregions.contains { isSubregionSelected($0.id) }
            if !remainingForCountry {
                config.selectedCountries.removeAll { $0.uppercased() == code }
            }
        } else {
            if !isCountrySelected(code) {
                config.selectedCountries.append(code)
            }
            config.selectedSubregions.append(subregion.id)
        }
        applyConfigChange()
    }

    func resetColoFilterToUSWest() {
        config.coloFilterMode = .byRegion
        config.selectedCountries = ["US"]
        config.selectedSubregions = ["us-west"]
        config.coloFilter = []
        applyConfigChange()
        showToast("已重置为美国西部（洛杉矶 VPS 默认）")
    }

    // MARK: - Bootstrap

    private func bootstrap() async {
        do {
            try await poolStore.load()
            entries = await poolStore.allEntries()
        } catch {
            errorMessage = "加载缓冲池失败: \(error.localizedDescription)"
        }

        refreshInterfaces()
        refreshXrayBinaryStatus()

        await scheduler.setProgressHandler { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.handleProgressUpdate(snapshot)
            }
        }

        if config.lanShareEnabled {
            await syncLANShareServer()
        }

        await runDirectCheck()
    }

    private func handleProgressUpdate(_ snapshot: TestProgressSnapshot) {
        progress = snapshot
        directCheckStatus = snapshot.directStatus
        isReverifyingManual = snapshot.isManualReverify

        switch snapshot.phase {
        case .idle, .paused, .error:
            Task { [weak self] in
                guard let self else { return }
                self.isLoopRunning = await self.scheduler.isLoopRunning()
                self.isReverifyingManual = await self.scheduler.isManualReverifyActive()
                await self.reloadEntries()
            }
        case .downloading, .reverifying, .coolingDown:
            Task { [weak self] in
                await self?.reloadEntries()
            }
        case .checkingDirect, .sampling, .probing:
            break
        }
    }

    private func reloadEntries() async {
        entries = await poolStore.allEntries()
    }

    // MARK: - Actions

    func refreshInterfaces() {
        availableInterfaces = InterfaceDetector.detectPhysicalInterfaces()
        if config.lanShareEnabled {
            updateLANShareDisplayAddress()
        }
    }

    func runDirectCheck() async {
        directCheckStatus = .checking
        let status = await scheduler.runDirectCheckOnly()
        directCheckStatus = status
    }

    func toggleStartPause() {
        Task {
            let running = await scheduler.isLoopRunning()
            let manualActive = await scheduler.isManualReverifyActive()
            if running || manualActive {
                await scheduler.pause()
                isLoopRunning = false
                isReverifyingManual = false
                showToast(manualActive ? "已停止全池复测" : "已暂停循环测速")
            } else {
                errorMessage = nil
                if let prereqErr = LoopScheduler.validatePrerequisites(for: config) {
                    errorMessage = prereqErr
                    return
                }
                await scheduler.start()
                isLoopRunning = await scheduler.isLoopRunning()
            }
        }
    }

    func triggerReverifyNow() {
        guard !isReverifyingManual else { return }
        guard !entries.isEmpty else { return }
        if let prereqErr = LoopScheduler.validatePrerequisites(for: config) {
            errorMessage = prereqErr
            return
        }

        let totalIPs = entries.count
        let batchSize = max(1, config.reverifyBatchSize)
        Task {
            let running = await scheduler.isLoopRunning()
            if running {
                let alreadyQueued = await scheduler.isManualReverifyActive()
                if alreadyQueued {
                    showToast("全池复测已在进行中")
                    return
                }
                await scheduler.triggerReverifyNow()
                isReverifyingManual = await scheduler.isManualReverifyActive()
                showToast("已预约全池分批复测（共 \(totalIPs) 个 IP，每批 \(batchSize) 个）")
            } else {
                isReverifyingManual = true
                showToast("开始全池分批复测（共 \(totalIPs) 个 IP，每批 \(batchSize) 个）")
                await scheduler.triggerReverifyNow()
                await reloadEntries()
                isReverifyingManual = await scheduler.isManualReverifyActive()
                if !isReverifyingManual {
                    showToast("全池复测已结束")
                }
            }
        }
    }

    func reverifySingle(ip: String) {
        Task {
            showToast("正在复测 \(ip)…")
            let result = await scheduler.reverifySingleIP(ip: ip)
            await reloadEntries()
            if let result {
                let speed = String(format: "%.2f", result.downloadSpeedMBps)
                let latency = String(format: "%.1f", result.avgLatencyMs)
                showToast("\(ip) 复测成功：\(speed) MB/s · \(latency) ms")
            } else {
                showToast("\(ip) 复测失败，已记录降权")
            }
        }
    }

    func togglePin(ip: String) {
        Task {
            do {
                let pinned = try await poolStore.togglePin(ip: ip)
                await reloadEntries()
                if let pinned {
                    showToast(pinned ? "已置顶 \(ip)" : "已取消置顶 \(ip)")
                }
            } catch {
                errorMessage = "更新置顶状态失败: \(error.localizedDescription)"
            }
        }
    }

    func removeEntry(ip: String) {
        Task {
            do {
                try await poolStore.remove(ip: ip)
                await reloadEntries()
                if selectedEntryID == ip {
                    selectedEntryID = nil
                }
                showToast("已移出 \(ip)")
            } catch {
                errorMessage = "移除条目失败: \(error.localizedDescription)"
            }
        }
    }

    func clearPool(keepPinned: Bool) {
        Task {
            do {
                try await poolStore.clear(keepPinned: keepPinned, persist: true)
                await reloadEntries()
                if let selectedID = selectedEntryID,
                   !entries.contains(where: { $0.id == selectedID }) {
                    selectedEntryID = nil
                }
                showToast(keepPinned ? "已清空未置顶条目" : "已清空缓冲池")
            } catch {
                errorMessage = "清空缓冲池失败: \(error.localizedDescription)"
            }
        }
    }

    func copyToPasteboard(_ text: String, toast: String? = nil) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showToast(toast ?? "已复制 \(text)")
    }

    func exportCSV() {
        Task {
            let content = await poolStore.exportCSV()
            presentSavePanel(
                defaultFileName: "cfspeedpool.csv",
                allowedTypes: [.commaSeparatedText],
                content: content
            )
        }
    }

    func exportTXT(topN: Int? = nil) {
        Task {
            let content = await poolStore.exportTXT(top: topN)
            let name = topN.map { "cfspeedpool_top\($0).txt" } ?? "cfspeedpool_ips.txt"
            presentSavePanel(
                defaultFileName: name,
                allowedTypes: [.plainText],
                content: content
            )
        }
    }

    private func presentSavePanel(
        defaultFileName: String,
        allowedTypes: [UTType],
        content: String
    ) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultFileName
        panel.allowedContentTypes = allowedTypes
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try AtomicFileWriter.write(Data(content.utf8), to: url)
            showToast("已导出至 \(url.lastPathComponent)")
        } catch {
            errorMessage = "导出失败: \(error.localizedDescription)"
        }
    }

    // MARK: - Config & Source Updates

    func applyConfigChange() {
        do {
            try config.save()
        } catch {
            errorMessage = "保存配置失败: \(error.localizedDescription)"
        }

        let currentConfig = config
        Task {
            do {
                try await poolStore.updateConfig(currentConfig, persist: true)
            } catch {
                self.errorMessage = "应用缓冲池配置失败: \(error.localizedDescription)"
            }
            await scheduler.updateConfig(currentConfig)
            await reloadEntries()
            await syncLANShareServer()
        }
    }

    func applySourceChange() {
        sourceManager.useBuiltInDefaults = useBuiltInDefaults
        sourceManager.customCIDRText = customCIDRText
        activeCIDRCount = (try? sourceManager.activeBlocks().count) ?? 0
        let updated = sourceManager
        Task {
            await scheduler.updateSourceManager(updated)
        }
    }

    func importIPFile(url: URL) {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let text = try IPSourceManager.loadCIDRText(from: url)
            let validation = IPSourceManager.validate(text)
            guard !validation.valid.isEmpty else {
                errorMessage = "所选文件中未找到有效的 IP 或 CIDR"
                return
            }
            if customCIDRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                customCIDRText = validation.valid.joined(separator: "\n")
            } else {
                customCIDRText += "\n" + validation.valid.joined(separator: "\n")
            }
            applySourceChange()
            showToast("已导入 \(validation.valid.count) 条有效 IP/CIDR")
        } catch {
            errorMessage = "读取文件失败: \(error.localizedDescription)"
        }
    }

    func refreshOfficialIPsOnline() {
        guard !isRefreshingOfficialIPs else { return }
        isRefreshingOfficialIPs = true
        officialIPRefreshFeedback = "正在拉取 Cloudflare 官方 IPv4 段…"

        Task {
            defer { isRefreshingOfficialIPs = false }
            var fetchedText: String?

            if let resolved = await InterfaceDetector.resolveNWInterface(preferredName: config.selectedInterfaceName) {
                for candidateIP in DirectCheckService.fallbackTraceIPs {
                    if let resp = try? await networkClient.httpGetText(
                        ip: candidateIP,
                        port: 443,
                        host: DirectCheckService.defaultTraceHost,
                        path: "/ips-v4",
                        timeoutMs: 4000,
                        interface: resolved.interface
                    ), resp.header.statusCode == 200 {
                        fetchedText = resp.body
                        break
                    }
                }
            }

            if fetchedText == nil, let url = URL(string: "https://www.cloudflare.com/ips-v4") {
                if let (data, response) = try? await URLSession.shared.data(from: url),
                   let http = response as? HTTPURLResponse,
                   http.statusCode == 200,
                   let text = String(data: data, encoding: .utf8) {
                    fetchedText = text
                }
            }

            guard let text = fetchedText else {
                officialIPRefreshFeedback = "拉取失败，请检查网络连接"
                return
            }

            let validated = IPSourceManager.validate(text)
            guard !validated.valid.isEmpty else {
                officialIPRefreshFeedback = "未解析到有效官方段"
                return
            }

            sourceManager.importedCIDRTexts = [validated.valid.joined(separator: "\n")]
            activeCIDRCount = (try? sourceManager.activeBlocks().count) ?? validated.valid.count
            let updated = sourceManager
            await scheduler.updateSourceManager(updated)
            officialIPRefreshFeedback = "已刷新 \(validated.valid.count) 个官方 IPv4 CIDR"
            showToast("已在线刷新 \(validated.valid.count) 个官方 CIDR")
        }
    }

    // MARK: - VLESS Proxy Mode Helpers

    var parsedVLESSConfig: Result<VLESSConfig, VLESSParseError> {
        do {
            return .success(try VLESSConfig.parse(config.vlessShareURI))
        } catch let err as VLESSParseError {
            return .failure(err)
        } catch {
            return .failure(.malformedURI)
        }
    }

    func refreshXrayBinaryStatus(debounceMs: UInt64 = 0) {
        xrayDetectTask?.cancel()
        xrayDetectGeneration &+= 1
        let gen = xrayDetectGeneration
        let customPath = config.xrayBinaryPath
        xrayDetectTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
                if Task.isCancelled { return }
            }
            let info = await XrayProxyTester.resolveXrayBinaryAsync(customPath: customPath)
            guard !Task.isCancelled, let self, self.xrayDetectGeneration == gen else { return }
            self.detectedXrayInfo = info
        }
    }

    func selectXrayBinary(url: URL) {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        config.xrayBinaryPath = url.path
        applyConfigChange()
        let selectedPath = url.path
        let fallbackName = url.lastPathComponent
        xrayDetectTask?.cancel()
        xrayDetectGeneration &+= 1
        let gen = xrayDetectGeneration
        xrayDetectTask = Task { [weak self] in
            let info = await XrayProxyTester.resolveXrayBinaryAsync(customPath: selectedPath)
            guard !Task.isCancelled, let self, self.xrayDetectGeneration == gen else { return }
            self.detectedXrayInfo = info
            if let info {
                self.showToast("已选择 Xray：\(info.version ?? fallbackName)")
            } else {
                self.errorMessage = "所选文件不可执行，请选择有效的 xray 二进制文件"
            }
        }
    }

    func testVLESSProxyConfiguration() {
        guard !isTestingVLESSProxy else { return }
        if let prereqErr = LoopScheduler.validatePrerequisites(for: config) {
            vlessTestFeedback = prereqErr
            return
        }

        guard let vless = try? VLESSConfig.parse(config.vlessShareURI),
              let binaryPath = XrayProxyTester.resolveXrayBinaryPath(customPath: config.xrayBinaryPath)?.path,
              let delayURL = URL(string: config.proxyDelayURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let downloadURL = URL(string: config.proxyDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            vlessTestFeedback = "VLESS 代理配置不完整，请检查链接、Xray 路径及测速 URL"
            return
        }

        isTestingVLESSProxy = true
        let sampleIP = entries.first?.ip ?? DirectCheckService.defaultTraceIP
        let samplePort = vless.port
        vlessTestFeedback = "正在通过物理网卡直连 \(sampleIP):\(samplePort) 启动 Xray 实测…"

        let preferredInterface = config.selectedInterfaceName
        let maxSec = min(max(2.0, config.proxyDownloadDurationSec), 5.0)
        let maxMB = min(max(1.0, config.proxyDownloadMaxMB), 15.0)
        let cachedVersion = detectedXrayInfo?.path == binaryPath ? detectedXrayInfo?.version : nil
        let tester = self.xrayTester

        Task { [weak self] in
            guard let self else { return }
            defer { self.isTestingVLESSProxy = false }

            guard let resolved = await InterfaceDetector.resolveNWInterface(preferredName: preferredInterface) else {
                self.vlessTestFeedback = "未检测到可用的物理网卡"
                return
            }

            let resolvedVersion: String?
            if let cachedVersion {
                resolvedVersion = cachedVersion
            } else {
                resolvedVersion = await XrayProxyTester.resolveXrayBinaryAsync(customPath: binaryPath)?.version
            }

            do {
                let res = try await tester.benchmarkCandidateIP(
                    ip: sampleIP,
                    port: samplePort,
                    vlessConfig: vless,
                    xrayBinaryPath: binaryPath,
                    delayURL: delayURL,
                    downloadURL: downloadURL,
                    maxDownloadDurationSec: maxSec,
                    maxDownloadMB: maxMB,
                    delayTimeoutSec: 8.0,
                    interface: resolved.interface
                )
                let delayStr = String(format: "%.0f", res.realDelayMs)
                let speedStr = String(format: "%.2f", res.downloadSpeedMBps)
                let mbStr = String(format: "%.1f", Double(res.bytesReceived) / 1_048_576.0)
                let ver = resolvedVersion ?? "Xray"
                self.vlessTestFeedback = "可用（\(resolved.info.name) → \(sampleIP):\(samplePort) · 真连接 \(delayStr) ms · \(speedStr) MB/s · 消耗 \(mbStr) MB · \(ver)）"
            } catch {
                self.vlessTestFeedback = "实测失败：\(error)"
            }
        }
    }

    func testConfiguredURL() {
        guard !isTestingURL else { return }
        guard let url = URL(string: config.testURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host != nil else {
            testURLFeedback = "URL 格式无效，请输入完整 https:// 地址"
            return
        }

        isTestingURL = true
        testURLFeedback = "正在通过物理网卡直连测试…"

        let port = config.port
        let preferredInterface = config.selectedInterfaceName
        let candidateIPs: [String] = {
            var list: [String] = []
            if let topIP = entries.first?.ip {
                list.append(topIP)
            }
            for ip in DirectCheckService.fallbackTraceIPs where !list.contains(ip) {
                list.append(ip)
            }
            return list
        }()

        Task {
            defer { isTestingURL = false }
            guard let resolved = await InterfaceDetector.resolveNWInterface(preferredName: preferredInterface) else {
                testURLFeedback = "未检测到可用的物理网卡"
                return
            }

            var lastError: Error?
            for candidateIP in candidateIPs {
                do {
                    let result = try await networkClient.downloadSpeedTest(
                        ip: candidateIP,
                        port: port,
                        url: url,
                        durationSec: 3.0,
                        interface: resolved.interface
                    )
                    let speedStr = String(format: "%.2f", result.downloadSpeedMBps)
                    testURLFeedback = "可用（\(resolved.info.name) · \(result.colo) · \(speedStr) MB/s）"
                    return
                } catch {
                    lastError = error
                    continue
                }
            }
            testURLFeedback = "测速失败：\(lastError.map { "\($0)" } ?? "所有备用节点均不可达")"
        }
    }

    // MARK: - LAN Share

    private func syncLANShareServer() async {
        if config.lanShareEnabled {
            do {
                let port = try await lanShareServer.start(port: config.lanSharePort)
                let ip = LANShareServer.localLANIPv4Address(preferredInterfaceName: config.selectedInterfaceName) ?? "127.0.0.1"
                lanShareAddress = "http://\(ip):\(port)"
            } catch {
                lanShareAddress = nil
                errorMessage = "启动局域网共享失败: \(error)"
            }
        } else {
            await lanShareServer.stop()
            lanShareAddress = nil
        }
    }

    private func updateLANShareDisplayAddress() {
        Task {
            if let port = await lanShareServer.listeningPort() {
                let ip = LANShareServer.localLANIPv4Address(preferredInterfaceName: config.selectedInterfaceName) ?? "127.0.0.1"
                lanShareAddress = "http://\(ip):\(port)"
            }
        }
    }

    // MARK: - LAN Peer Sync

    func startLANPeerDiscovery() {
        let localPort: UInt16? = config.lanShareEnabled ? config.lanSharePort : nil
        lanPeerBrowser.start(localPort: localPort) { [weak self] peers in
            Task { @MainActor [weak self] in
                self?.discoveredLANPeers = peers
            }
        }
    }

    func stopLANPeerDiscovery() {
        lanPeerBrowser.stop()
    }

    func refreshLANPeers() {
        guard !isDiscoveringLANPeers else { return }
        isDiscoveringLANPeers = true
        let localPort: UInt16? = config.lanShareEnabled ? config.lanSharePort : nil
        startLANPeerDiscovery()

        Task { [weak self] in
            let peers = await LANPeerBrowser.discoverOnce(timeoutSeconds: 2.0, localPort: localPort)
            guard let self else { return }
            if !peers.isEmpty {
                self.discoveredLANPeers = peers
            } else {
                self.discoveredLANPeers = self.lanPeerBrowser.currentPeers()
            }
            self.isDiscoveringLANPeers = false
        }
    }

    @discardableResult
    func addLANPeer(_ raw: String) -> Bool {
        guard let normalized = LANPoolSyncService.normalizePeerEndpoint(raw) else {
            lanSyncFeedback = "对端地址格式无效，请输入如 192.168.1.20:18080"
            return false
        }
        let endpoint = "\(normalized.host):\(normalized.port)"
        if config.lanSyncPeers.contains(endpoint) {
            lanSyncFeedback = "对端 \(endpoint) 已在同步列表中"
            return false
        }
        config.lanSyncPeers.append(endpoint)
        applyConfigChange()
        lanSyncFeedback = "已添加对端 \(endpoint)"
        showToast("已添加同步对端 \(endpoint)")
        return true
    }

    func removeLANPeer(_ peer: String) {
        config.lanSyncPeers.removeAll { $0 == peer }
        applyConfigChange()
        showToast("已移除同步对端 \(peer)")
    }

    func syncLANPeersNow() {
        guard !isSyncingLANPeers else { return }
        let peers = config.lanSyncPeers
        guard !peers.isEmpty else {
            lanSyncFeedback = "请先添加至少一个局域网对端"
            return
        }

        isSyncingLANPeers = true
        lanSyncFeedback = "正在从 \(peers.count) 个对端拉取并合并…"
        let preferredInterface = config.selectedInterfaceName

        Task { [weak self] in
            guard let self else { return }
            defer { self.isSyncingLANPeers = false }

            let batch = await self.lanSyncService.syncAll(
                peers: peers,
                poolStore: self.poolStore,
                preferredInterfaceName: preferredInterface
            )
            self.lastPeerSyncBatchResult = batch
            await self.reloadEntries()

            let summary = batch.totalSummary
            if batch.failedCount == 0 {
                let message = "同步完成（\(batch.succeededCount) 个对端）：新增 \(summary.addedCount) / 更新 \(summary.updatedCount) / 淘汰 \(summary.evictedCount)"
                self.lanSyncFeedback = message
                self.showToast(message)
            } else if batch.succeededCount > 0 {
                let failedDetails = batch.results
                    .filter { !$0.success }
                    .map { "\($0.peer) (\($0.errorMessage ?? "失败"))" }
                    .joined(separator: "、")
                let message = "部分完成（\(batch.succeededCount)/\(batch.results.count)）：新增 \(summary.addedCount) / 更新 \(summary.updatedCount) / 淘汰 \(summary.evictedCount)；失败：\(failedDetails)"
                self.lanSyncFeedback = message
                self.showToast("已合并 \(batch.succeededCount) 个对端，\(batch.failedCount) 个失败")
            } else {
                let firstError = batch.results.first?.errorMessage ?? "无法连接对端"
                let message = "同步失败：\(firstError)"
                self.lanSyncFeedback = message
                self.showToast(message)
            }
        }
    }

    // MARK: - Toast

    func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.statusToast = nil
        }
    }
}
