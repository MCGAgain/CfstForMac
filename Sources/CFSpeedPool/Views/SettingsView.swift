import CFSpeedPoolCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        TabView {
            NetworkSettingsTab(appState: appState)
                .tabItem {
                    Label("网络与测速", systemImage: "network")
                }

            PoolScoringSettingsTab(appState: appState)
                .tabItem {
                    Label("缓冲池与评分", systemImage: "slider.horizontal.3")
                }

            IPSourceSettingsTab(appState: appState)
                .tabItem {
                    Label("IP 源管理", systemImage: "list.bullet.rectangle")
                }

            LANShareSettingsTab(appState: appState)
                .tabItem {
                    Label("局域网共享", systemImage: "bonjour")
                }
        }
        .frame(width: 580, height: 480)
        .padding(8)
    }
}

// MARK: - Tab 1: Network & Speed Test

private struct NetworkSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("物理网卡与防走代理校验") {
                HStack {
                    Picker("物理网卡", selection: $appState.config.selectedInterfaceName) {
                        Text("自动检测（推荐）").tag(String?.none)
                        ForEach(appState.availableInterfaces) { iface in
                            Text("\(iface.name) (\(iface.ipv4Address)\(iface.isPrimary ? " · 主网卡" : ""))")
                                .tag(Optional(iface.name))
                        }
                    }
                    .onChange(of: appState.config.selectedInterfaceName) { _, _ in
                        appState.applyConfigChange()
                        Task { await appState.runDirectCheck() }
                    }

                    Button {
                        appState.refreshInterfaces()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新活动物理网卡列表")
                }

                Toggle("开测前校验直连地区（防止误走代理污染池）", isOn: $appState.config.checkDirectBeforeTest)
                    .onChange(of: appState.config.checkDirectBeforeTest) { _, _ in
                        appState.applyConfigChange()
                    }

                TextField("预期直连国家码", text: $appState.config.expectedCountryCode)
                    .onSubmit { appState.applyConfigChange() }
                    .onChange(of: appState.config.expectedCountryCode) { _, _ in
                        appState.applyConfigChange()
                    }
            }

            Section("测速地址与参数") {
                HStack {
                    TextField("测速 URL", text: $appState.config.testURL)
                        .onChange(of: appState.config.testURL) { _, _ in
                            appState.applyConfigChange()
                        }

                    Button(appState.isTestingURL ? "测试中…" : "一键测试") {
                        appState.testConfiguredURL()
                    }
                    .disabled(appState.isTestingURL)
                }

                if let feedback = appState.testURLFeedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("提示：默认使用 Cloudflare 官方测速源；若遇限流，可替换为自建 Cloudflare Workers / Pages 测速地址。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("阶段一探测模式", selection: $appState.config.testMode) {
                    Text("TCPing（快速推荐）").tag(ProbeMode.tcping)
                    Text("HTTPing (TLS HEAD)").tag(ProbeMode.httping)
                }
                .onChange(of: appState.config.testMode) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "目标端口：\(appState.config.port)",
                    value: $appState.config.port,
                    in: 1...65535
                )
                .onChange(of: appState.config.port) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "阶段一并发数：\(appState.config.concurrency)",
                    value: $appState.config.concurrency,
                    in: 20...500,
                    step: 10
                )
                .onChange(of: appState.config.concurrency) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "每轮 /24 抽样上限：\(appState.config.maxSamplePerRound == 0 ? "全量" : "\(appState.config.maxSamplePerRound)")",
                    value: $appState.config.maxSamplePerRound,
                    in: 0...10000,
                    step: 50
                )
                .onChange(of: appState.config.maxSamplePerRound) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "单 IP 下载时长：\(Int(appState.config.downloadDurationSec)) 秒",
                    value: $appState.config.downloadDurationSec,
                    in: 3...20,
                    step: 1
                )
                .onChange(of: appState.config.downloadDurationSec) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "轮次冷却时间：\(appState.config.roundCooldownSec) 秒",
                    value: $appState.config.roundCooldownSec,
                    in: 0...3600,
                    step: 15
                )
                .onChange(of: appState.config.roundCooldownSec) { _, _ in
                    appState.applyConfigChange()
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Tab 2: Pool & Scoring

private struct PoolScoringSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("缓冲池容量与硬过滤") {
                Stepper(
                    "缓冲池容量 Top N：\(appState.config.poolCapacity)",
                    value: $appState.config.poolCapacity,
                    in: 5...500,
                    step: 5
                )
                .onChange(of: appState.config.poolCapacity) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "延迟上限：\(Int(appState.config.maxLatencyMs)) ms",
                    value: $appState.config.maxLatencyMs,
                    in: 50...2000,
                    step: 25
                )
                .onChange(of: appState.config.maxLatencyMs) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "延迟下限：\(Int(appState.config.minLatencyMs)) ms",
                    value: $appState.config.minLatencyMs,
                    in: 0...500,
                    step: 10
                )
                .onChange(of: appState.config.minLatencyMs) { _, _ in
                    appState.applyConfigChange()
                }

                HStack {
                    Text("最大丢包率")
                    Spacer()
                    Text(String(format: "%.0f%%", appState.config.maxLossRate * 100))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Slider(value: $appState.config.maxLossRate, in: 0.0...0.5, step: 0.05)
                        .frame(width: 180)
                        .onChange(of: appState.config.maxLossRate) { _, _ in
                            appState.applyConfigChange()
                        }
                }

                HStack {
                    Text("最低下载速度")
                    Spacer()
                    Text(String(format: "%.1f MB/s", appState.config.minSpeedMBps))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Slider(value: $appState.config.minSpeedMBps, in: 0.0...50.0, step: 0.5)
                        .frame(width: 180)
                        .onChange(of: appState.config.minSpeedMBps) { _, _ in
                            appState.applyConfigChange()
                        }
                }
            }

            Section("综合评分权重与基准") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("速度权重 \(Int(round(appState.config.speedWeight * 100)))%")
                        Spacer()
                        Text("延迟权重 \(Int(round((1.0 - appState.config.speedWeight) * 100)))%")
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                    Slider(value: $appState.config.speedWeight, in: 0.0...1.0, step: 0.05)
                        .onChange(of: appState.config.speedWeight) { _, _ in
                            appState.applyConfigChange()
                        }
                }

                Picker("速度参考基准", selection: $appState.config.speedReferenceMode) {
                    Text("自适应 max(池内 P90, 2.0 MB/s)").tag(SpeedReferenceMode.adaptive)
                    Text("手动固定基准").tag(SpeedReferenceMode.manual)
                }
                .onChange(of: appState.config.speedReferenceMode) { _, _ in
                    appState.applyConfigChange()
                }

                if appState.config.speedReferenceMode == .manual {
                    Stepper(
                        "手动速度基准：\(Int(appState.config.manualSpeedReferenceMBps)) MB/s",
                        value: $appState.config.manualSpeedReferenceMBps,
                        in: 2...200,
                        step: 2
                    )
                    .onChange(of: appState.config.manualSpeedReferenceMBps) { _, _ in
                        appState.applyConfigChange()
                    }
                }
            }

            Section("防僵尸定期复测") {
                Stepper(
                    "每 \(appState.config.reverifyEveryNRounds) 轮探索后执行 1 轮复测",
                    value: $appState.config.reverifyEveryNRounds,
                    in: 1...20
                )
                .onChange(of: appState.config.reverifyEveryNRounds) { _, _ in
                    appState.applyConfigChange()
                }

                Stepper(
                    "过期复测阈值：\(String(format: "%.1f", appState.config.staleHours)) 小时",
                    value: $appState.config.staleHours,
                    in: 0.5...24.0,
                    step: 0.5
                )
                .onChange(of: appState.config.staleHours) { _, _ in
                    appState.applyConfigChange()
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Tab 3: IP Sources

private struct IPSourceSettingsTab: View {
    @Bindable var appState: AppState
    @State private var isImportingFile = false

    var body: some View {
        Form {
            Section("内置官方 CIDR") {
                Toggle("启用内置 Cloudflare 官方 IPv4 段（\(appState.builtInCIDRCount) 段）", isOn: $appState.useBuiltInDefaults)
                    .onChange(of: appState.useBuiltInDefaults) { _, _ in
                        appState.applySourceChange()
                    }

                HStack {
                    Button(appState.isRefreshingOfficialIPs ? "刷新中…" : "一键在线刷新官方段") {
                        appState.refreshOfficialIPsOnline()
                    }
                    .disabled(appState.isRefreshingOfficialIPs)

                    Button("导入本地 .txt 文件…") {
                        isImportingFile = true
                    }

                    Spacer()

                    Text("当前生效：\(appState.activeCIDRCount) 段")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                if let feedback = appState.officialIPRefreshFeedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("自定义 CIDR / 单 IP（每行一条，支持 # 注释）") {
                TextEditor(text: $appState.customCIDRText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 120)
                    .onChange(of: appState.customCIDRText) { _, _ in
                        appState.applySourceChange()
                    }
            }

            Section("机房地区码过滤") {
                TextField("留空表示不过滤，逗号分隔如 HKG,NRT,SJC", text: $appState.coloFilterText)
            }
        }
        .formStyle(.grouped)
        .fileImporter(
            isPresented: $isImportingFile,
            allowedContentTypes: [.plainText],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                appState.importIPFile(url: url)
            }
        }
    }
}

// MARK: - Tab 4: LAN Share

private struct LANShareSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("局域网只读共享") {
                Toggle("启用局域网只读 HTTP 共享（方便第二台 Mac 直接拉取结果）", isOn: $appState.config.lanShareEnabled)
                    .onChange(of: appState.config.lanShareEnabled) { _, _ in
                        appState.applyConfigChange()
                    }

                Stepper(
                    "监听端口：\(appState.config.lanSharePort)",
                    value: Binding(
                        get: { Int(appState.config.lanSharePort) },
                        set: { appState.config.lanSharePort = UInt16(clamping: $0) }
                    ),
                    in: 1024...65535
                )
                .onChange(of: appState.config.lanSharePort) { _, _ in
                    appState.applyConfigChange()
                }
            }

            if let base = appState.lanShareAddress {
                Section("可用只读接口") {
                    lanEndpointRow(title: "JSON 完整缓冲池", url: "\(base)/pool.json")
                    lanEndpointRow(title: "CSV 表格", url: "\(base)/pool.csv")
                    lanEndpointRow(title: "Top #1 最优 IP", url: "\(base)/best.txt")
                }
            } else {
                Section {
                    Text("开启后将在本机局域网提供只读 HTTP 接口，避免同一宽带下多台 Mac 同时下载测速互抢带宽。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func lanEndpointRow(title: String, url: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                Text(url)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("复制") {
                appState.copyToPasteboard(url)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
