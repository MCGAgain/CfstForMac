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
        .frame(width: 620, height: 580)
        .padding(8)
    }
}

// MARK: - Reusable Editable Numeric Controls

private struct EditableNumberField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    var unit: String? = nil
    var zeroLabel: String? = nil

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int = 1,
        unit: String? = nil,
        zeroLabel: String? = nil
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.unit = unit
        self.zeroLabel = zeroLabel
        self._text = State(initialValue: "\(value.wrappedValue)")
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                if let zeroLabel, value == 0 {
                    Text(zeroLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                TextField("", text: $text)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 86)
                    .focused($isFocused)
                    .onSubmit { commitText() }
                    .onChange(of: text) { _, newText in
                        let trimmed = newText.trimmingCharacters(in: .whitespaces)
                        if let parsed = Int(trimmed), range.contains(parsed), parsed != value {
                            value = parsed
                        }
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused {
                            commitText()
                        }
                    }
                    .onChange(of: value) { _, newValue in
                        if Int(text.trimmingCharacters(in: .whitespaces)) != newValue {
                            text = "\(newValue)"
                        }
                    }

                if let unit {
                    Text(unit)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, alignment: .leading)
                }

                Stepper("", value: $value, in: range, step: step)
                    .labelsHidden()
            }
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let parsed = Int(trimmed) {
            let clamped = min(max(parsed, range.lowerBound), range.upperBound)
            if value != clamped {
                value = clamped
            }
            text = "\(clamped)"
        } else {
            text = "\(value)"
        }
    }
}

private struct EditableDoubleField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1.0
    var unit: String? = nil
    var fractionDigits: Int = 1

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1.0,
        unit: String? = nil,
        fractionDigits: Int = 1
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.unit = unit
        self.fractionDigits = fractionDigits
        self._text = State(initialValue: Self.format(value.wrappedValue, fractionDigits: fractionDigits))
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField("", text: $text)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 86)
                    .focused($isFocused)
                    .onSubmit { commitText() }
                    .onChange(of: text) { _, newText in
                        let trimmed = newText.trimmingCharacters(in: .whitespaces)
                        if let parsed = Double(trimmed), range.contains(parsed), abs(parsed - value) > 1e-9 {
                            value = parsed
                        }
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused {
                            commitText()
                        }
                    }
                    .onChange(of: value) { _, newValue in
                        let parsed = Double(text.trimmingCharacters(in: .whitespaces))
                        if parsed == nil || abs((parsed ?? 0) - newValue) > 1e-9 {
                            text = Self.format(newValue, fractionDigits: fractionDigits)
                        }
                    }

                if let unit {
                    Text(unit)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, alignment: .leading)
                }

                Stepper("", value: $value, in: range, step: step)
                    .labelsHidden()
            }
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let parsed = Double(trimmed) {
            let clamped = min(max(parsed, range.lowerBound), range.upperBound)
            if abs(value - clamped) > 1e-9 {
                value = clamped
            }
            text = Self.format(clamped, fractionDigits: fractionDigits)
        } else {
            text = Self.format(value, fractionDigits: fractionDigits)
        }
    }

    private static func format(_ value: Double, fractionDigits: Int) -> String {
        String(format: "%.\(fractionDigits)f", value)
    }
}

// MARK: - Tab 1: Network & Speed Test

private struct NetworkSettingsTab: View {
    @Bindable var appState: AppState
    @State private var revealVLESSURI = false
    @State private var isSelectingXrayBinary = false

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

            Section("阶段二测速模式") {
                Picker("测速方式", selection: $appState.config.benchmarkMode) {
                    Text("直连 HTTP 测速").tag(BenchmarkMode.directHTTP)
                    Text("VLESS 代理实测（对齐 v2rayN）").tag(BenchmarkMode.vlessProxy)
                }
                .pickerStyle(.segmented)
                .onChange(of: appState.config.benchmarkMode) { _, newMode in
                    if newMode == .vlessProxy {
                        appState.refreshXrayBinaryStatus()
                    }
                    appState.applyConfigChange()
                }

                if appState.config.benchmarkMode == .vlessProxy {
                    Text("阶段一仍零回源直连筛选地区机房；阶段二通过本地物理网卡中继 + 临时 Xray 实测真连接延迟与真实代理下载速度，100% 绕过 v2rayN TUN。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("直接向 Cloudflare 边缘节点发起 HTTPS 下载测速，不经过自建 VPS；适合先海选节点或配合自建测速 URL 使用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if appState.config.benchmarkMode == .vlessProxy {
                Section("VLESS 节点与 Xray 内核") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Group {
                                if revealVLESSURI {
                                    TextField("vless://uuid@domain:443?type=ws&security=tls&...", text: $appState.config.vlessShareURI)
                                } else {
                                    SecureField("粘贴 vless:// 节点分享链接", text: $appState.config.vlessShareURI)
                                }
                            }
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: appState.config.vlessShareURI) { _, _ in
                                appState.applyConfigChange()
                            }

                            Button {
                                revealVLESSURI.toggle()
                            } label: {
                                Image(systemName: revealVLESSURI ? "eye.slash" : "eye")
                            }
                            .help(revealVLESSURI ? "隐藏节点链接" : "显示节点链接")
                        }

                        switch appState.parsedVLESSConfig {
                        case .success(let parsed):
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.caption)
                                Text(parsed.sanitizedSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Spacer()
                                if parsed.port != appState.config.port {
                                    Button("同步端口 \(parsed.port)") {
                                        appState.config.port = parsed.port
                                        appState.applyConfigChange()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        case .failure(let err):
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                Text(err.description)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("Xray 路径（留空自动查找 v2rayN / Homebrew）", text: $appState.config.xrayBinaryPath)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: appState.config.xrayBinaryPath) { _, _ in
                                    appState.applyConfigChange()
                                    appState.refreshXrayBinaryStatus(debounceMs: 250)
                                }

                            Button("选择…") {
                                isSelectingXrayBinary = true
                            }

                            Button {
                                appState.refreshXrayBinaryStatus()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .help("重新检测本地 Xray 内核")
                        }

                        if let info = appState.detectedXrayInfo {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.caption)
                                Text("\(info.isAutoDetected ? "自动检测到" : "已指定") \(info.version ?? "Xray") · \(info.path)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                                    .font(.caption)
                                Text("未找到 Xray 可执行文件，请安装 v2rayN / Homebrew xray 或手动选择")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }

                    TextField("真连接延迟 URL", text: $appState.config.proxyDelayURL)
                        .onChange(of: appState.config.proxyDelayURL) { _, _ in
                            appState.applyConfigChange()
                        }

                    HStack {
                        TextField("代理下载测速 URL", text: $appState.config.proxyDownloadURL)
                            .onChange(of: appState.config.proxyDownloadURL) { _, _ in
                                appState.applyConfigChange()
                            }

                        Button(appState.isTestingVLESSProxy ? "实测中…" : "一键测试代理") {
                            appState.testVLESSProxyConfiguration()
                        }
                        .disabled(appState.isTestingVLESSProxy)
                    }

                    if let feedback = appState.vlessTestFeedback {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("低流量防护（保护 VPS / CF 额度）") {
                    EditableDoubleField(
                        title: "单 IP 最长下载",
                        value: $appState.config.proxyDownloadDurationSec,
                        range: 1...30,
                        step: 1,
                        unit: "秒",
                        fractionDigits: 0
                    )
                    .onChange(of: appState.config.proxyDownloadDurationSec) { _, _ in
                        appState.applyConfigChange()
                    }

                    EditableDoubleField(
                        title: "单 IP 流量上限",
                        value: $appState.config.proxyDownloadMaxMB,
                        range: 1...200,
                        step: 5,
                        unit: "MB",
                        fractionDigits: 0
                    )
                    .onChange(of: appState.config.proxyDownloadMaxMB) { _, _ in
                        appState.applyConfigChange()
                    }

                    Text("时间或流量上限先触发即立刻停止（默认 5 秒 / 15 MB），避免测速消耗过多 VPS 流量。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("测速地址与参数") {
                if appState.config.benchmarkMode == .directHTTP {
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
                }

                Picker("阶段一探测模式", selection: $appState.config.testMode) {
                    Text("TCPing（快速推荐）").tag(ProbeMode.tcping)
                    Text("HTTPing (TLS HEAD)").tag(ProbeMode.httping)
                }
                .onChange(of: appState.config.testMode) { _, _ in
                    appState.applyConfigChange()
                }

                VStack(alignment: .leading, spacing: 6) {
                    EditableNumberField(
                        title: "目标端口",
                        value: $appState.config.port,
                        range: 1...65535,
                        step: 1
                    )
                    .onChange(of: appState.config.port) { _, _ in
                        appState.applyConfigChange()
                    }

                    HStack(spacing: 6) {
                        Text("CF HTTPS 常用端口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        ForEach([443, 2053, 2083, 2087, 2096, 8443], id: \.self) { preset in
                            Button("\(preset)") {
                                appState.config.port = preset
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(appState.config.port == preset ? .accentColor : nil)
                            .font(.caption.monospacedDigit())
                        }
                    }
                }

                EditableNumberField(
                    title: "阶段一并发数",
                    value: $appState.config.concurrency,
                    range: 1...1000,
                    step: 10
                )
                .onChange(of: appState.config.concurrency) { _, _ in
                    appState.applyConfigChange()
                }

                EditableNumberField(
                    title: "单 IP 探测次数",
                    value: $appState.config.pingCount,
                    range: 1...20,
                    step: 1,
                    unit: "次"
                )
                .onChange(of: appState.config.pingCount) { _, _ in
                    appState.applyConfigChange()
                }

                EditableNumberField(
                    title: "探测超时",
                    value: $appState.config.pingTimeoutMs,
                    range: 200...10000,
                    step: 100,
                    unit: "ms"
                )
                .onChange(of: appState.config.pingTimeoutMs) { _, _ in
                    appState.applyConfigChange()
                }

                EditableNumberField(
                    title: "每轮 /24 抽样上限",
                    value: $appState.config.maxSamplePerRound,
                    range: 0...50000,
                    step: 50,
                    zeroLabel: "全量"
                )
                .onChange(of: appState.config.maxSamplePerRound) { _, _ in
                    appState.applyConfigChange()
                }

                EditableNumberField(
                    title: "每轮下载测速数",
                    value: $appState.config.downloadCount,
                    range: 1...100,
                    step: 1,
                    unit: "个"
                )
                .onChange(of: appState.config.downloadCount) { _, _ in
                    appState.applyConfigChange()
                }

                if appState.config.benchmarkMode == .directHTTP {
                    EditableDoubleField(
                        title: "单 IP 下载时长",
                        value: $appState.config.downloadDurationSec,
                        range: 1...60,
                        step: 1,
                        unit: "秒",
                        fractionDigits: 0
                    )
                    .onChange(of: appState.config.downloadDurationSec) { _, _ in
                        appState.applyConfigChange()
                    }
                }

                EditableNumberField(
                    title: "轮次冷却时间",
                    value: $appState.config.roundCooldownSec,
                    range: 0...3600,
                    step: 15,
                    unit: "秒"
                )
                .onChange(of: appState.config.roundCooldownSec) { _, _ in
                    appState.applyConfigChange()
                }

                VStack(alignment: .leading, spacing: 6) {
                    EditableNumberField(
                        title: "自动暂停轮数",
                        value: $appState.config.maxAutoRounds,
                        range: 0...500,
                        step: 1,
                        unit: "轮",
                        zeroLabel: "不限"
                    )
                    .onChange(of: appState.config.maxAutoRounds) { _, _ in
                        appState.applyConfigChange()
                    }

                    HStack(spacing: 6) {
                        Text("快捷设置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        ForEach([(0, "不限"), (3, "3 轮"), (5, "5 轮"), (10, "10 轮")], id: \.0) { preset in
                            Button(preset.1) {
                                appState.config.maxAutoRounds = preset.0
                                appState.applyConfigChange()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(appState.config.maxAutoRounds == preset.0 ? .accentColor : nil)
                            .font(.caption.monospacedDigit())
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(
            isPresented: $isSelectingXrayBinary,
            allowedContentTypes: [.unixExecutable, .item],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                appState.selectXrayBinary(url: url)
            }
        }
    }
}

// MARK: - Tab 2: Pool & Scoring

private struct PoolScoringSettingsTab: View {
    @Bindable var appState: AppState
    @State private var showClearPoolConfirmation = false

    var body: some View {
        Form {
            Section("缓冲池容量与硬过滤") {
                EditableNumberField(
                    title: "缓冲池容量 Top N",
                    value: $appState.config.poolCapacity,
                    range: 5...500,
                    step: 5
                )
                .onChange(of: appState.config.poolCapacity) { _, _ in
                    appState.applyConfigChange()
                }

                EditableDoubleField(
                    title: "延迟上限",
                    value: $appState.config.maxLatencyMs,
                    range: 50...9999,
                    step: 25,
                    unit: "ms",
                    fractionDigits: 0
                )
                .onChange(of: appState.config.maxLatencyMs) { _, _ in
                    appState.applyConfigChange()
                }

                EditableDoubleField(
                    title: "延迟下限",
                    value: $appState.config.minLatencyMs,
                    range: 0...5000,
                    step: 10,
                    unit: "ms",
                    fractionDigits: 0
                )
                .onChange(of: appState.config.minLatencyMs) { _, _ in
                    appState.applyConfigChange()
                }

                EditableDoubleField(
                    title: "最大丢包率",
                    value: Binding(
                        get: { appState.config.maxLossRate * 100.0 },
                        set: { appState.config.maxLossRate = max(0.0, min(1.0, $0 / 100.0)) }
                    ),
                    range: 0...100,
                    step: 5,
                    unit: "%",
                    fractionDigits: 0
                )
                .onChange(of: appState.config.maxLossRate) { _, _ in
                    appState.applyConfigChange()
                }

                EditableDoubleField(
                    title: "最低下载速度",
                    value: $appState.config.minSpeedMBps,
                    range: 0...500,
                    step: 0.5,
                    unit: "MB/s",
                    fractionDigits: 1
                )
                .onChange(of: appState.config.minSpeedMBps) { _, _ in
                    appState.applyConfigChange()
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
                    Text("自适应 max(池内 P90, 0.5 MB/s)").tag(SpeedReferenceMode.adaptive)
                    Text("手动固定基准").tag(SpeedReferenceMode.manual)
                }
                .onChange(of: appState.config.speedReferenceMode) { _, _ in
                    appState.applyConfigChange()
                }

                if appState.config.speedReferenceMode == .manual {
                    EditableDoubleField(
                        title: "手动速度基准",
                        value: $appState.config.manualSpeedReferenceMBps,
                        range: 1...500,
                        step: 2,
                        unit: "MB/s",
                        fractionDigits: 1
                    )
                    .onChange(of: appState.config.manualSpeedReferenceMBps) { _, _ in
                        appState.applyConfigChange()
                    }
                }
            }

            Section("防僵尸定期复测") {
                EditableNumberField(
                    title: "探索复测间隔",
                    value: $appState.config.reverifyEveryNRounds,
                    range: 1...50,
                    step: 1,
                    unit: "轮"
                )
                .onChange(of: appState.config.reverifyEveryNRounds) { _, _ in
                    appState.applyConfigChange()
                }

                EditableDoubleField(
                    title: "过期复测阈值",
                    value: $appState.config.staleHours,
                    range: 0.5...72.0,
                    step: 0.5,
                    unit: "小时",
                    fractionDigits: 1
                )
                .onChange(of: appState.config.staleHours) { _, _ in
                    appState.applyConfigChange()
                }

                EditableNumberField(
                    title: "每批复测数量",
                    value: $appState.config.reverifyBatchSize,
                    range: 1...100,
                    step: 1,
                    unit: "个"
                )
                .onChange(of: appState.config.reverifyBatchSize) { _, _ in
                    appState.applyConfigChange()
                }

                Text("点击「立即复测」或触发过期复测时，将按每批数量分批执行、批间按「轮次冷却时间」间隔，直至全部目标 IP 复测完成。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("数据管理") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前缓冲池共有 \(appState.entries.count) 条记录")
                            .font(.callout)
                            .monospacedDigit()
                        Text("可选择仅清空未置顶条目，或彻底清空全部记录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        showClearPoolConfirmation = true
                    } label: {
                        Label("清空缓冲池", systemImage: "trash")
                    }
                    .disabled(appState.entries.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "确定清空当前缓冲池？",
            isPresented: $showClearPoolConfirmation,
            titleVisibility: .visible
        ) {
            Button("仅清空未置顶", role: .destructive) {
                appState.clearPool(keepPinned: true)
            }
            Button("全部清空（含置顶）", role: .destructive) {
                appState.clearPool(keepPinned: false)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空操作会立即同步保存到本地，无法撤销。")
        }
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

            Section("地区与机房筛选") {
                Picker("筛选模式", selection: $appState.config.coloFilterMode) {
                    Text("不限（全部机房）").tag(ColoFilterMode.any)
                    Text("按国家与地区筛选").tag(ColoFilterMode.byRegion)
                }
                .pickerStyle(.segmented)
                .onChange(of: appState.config.coloFilterMode) { _, _ in
                    appState.applyConfigChange()
                }

                if appState.config.coloFilterMode == .byRegion {
                    HStack {
                        Text("快捷预设")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重置为美国西部（洛杉矶 VPS 默认）") {
                            appState.resetColoFilterToUSWest()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("国家 / 地区（多选）")
                            .font(.callout.weight(.medium))

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 86), spacing: 8)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(ColoDirectory.countries) { country in
                                let selected = appState.isCountrySelected(country.code)
                                Button {
                                    appState.toggleCountry(country)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.caption)
                                        Text(country.name)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(selected ? .accentColor : nil)
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    let multiSubregionCountries = ColoDirectory.countries.filter {
                        appState.isCountrySelected($0.code) && $0.hasMultipleSubregions
                    }
                    if !multiSubregionCountries.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("细分区域（多选）")
                                .font(.callout.weight(.medium))

                            ForEach(multiSubregionCountries) { country in
                                VStack(alignment: .leading, spacing: 6) {
                                    if multiSubregionCountries.count > 1 {
                                        Text(country.name)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }

                                    ForEach(country.subregions) { subregion in
                                        Toggle(isOn: Binding(
                                            get: { appState.isSubregionSelected(subregion.id) },
                                            set: { _ in appState.toggleSubregion(subregion, in: country) }
                                        )) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text("\(subregion.name) (\(subregion.colos.map(\.code).joined(separator: ", ")))")
                                                    .font(.callout)
                                                Text(subregion.colos.map(\.chineseName).joined(separator: "、"))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .toggleStyle(.checkbox)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    TextField(
                        "补充自定义机房三字码（可选，逗号分隔如 SJC,NRT）",
                        text: $appState.coloFilterText
                    )

                    let allowedCount = appState.config.effectiveAllowedColos.count
                    VStack(alignment: .leading, spacing: 3) {
                        if allowedCount > 0 {
                            Text("已生效：\(appState.config.coloFilterSummary)（共 \(allowedCount) 个机房）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                        } else {
                            Text("当前未选定具体机房（等同于不限）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        Text("阶段一将自动通过 HTTPing 预筛选目标机房，避免无效下载测速。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                } else {
                    Text("当前不限制机房地区，阶段一将保留所有通过延迟筛选的 Cloudflare 节点。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
    @State private var manualPeerInput: String = ""

    var body: some View {
        Form {
            Section("局域网只读共享") {
                Toggle("启用局域网只读 HTTP 共享（方便第二台 Mac 直接拉取结果）", isOn: $appState.config.lanShareEnabled)
                    .onChange(of: appState.config.lanShareEnabled) { _, _ in
                        appState.applyConfigChange()
                    }

                EditableNumberField(
                    title: "监听端口",
                    value: Binding(
                        get: { Int(appState.config.lanSharePort) },
                        set: { appState.config.lanSharePort = UInt16(clamping: $0) }
                    ),
                    range: 1024...65535,
                    step: 1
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

            Section("对端合并同步") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("自动发现的局域网对端 (Bonjour)")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Button {
                            appState.refreshLANPeers()
                        } label: {
                            Label(appState.isDiscoveringLANPeers ? "扫描中…" : "刷新", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isDiscoveringLANPeers)
                    }

                    if appState.discoveredLANPeers.isEmpty {
                        Text("暂未发现局域网内其他开启共享的 CFSpeedPool 实例")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.discoveredLANPeers) { peer in
                            let alreadyAdded = appState.config.lanSyncPeers.contains(peer.endpointString)
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.name)
                                        .font(.callout)
                                    Text(peer.endpointString)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(alreadyAdded ? "已添加" : "添加") {
                                    appState.addLANPeer(peer.endpointString)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(alreadyAdded)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("手动添加对端，如 192.168.1.20:18080", text: $manualPeerInput)
                            .textFieldStyle(.roundedBorder)
                            .monospacedDigit()
                            .onSubmit { submitManualPeer() }

                        Button("添加") {
                            submitManualPeer()
                        }
                        .disabled(manualPeerInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if appState.config.lanSyncPeers.isEmpty {
                        Text("尚未配置同步对端")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.config.lanSyncPeers, id: \.self) { peer in
                            HStack {
                                Image(systemName: "desktopcomputer")
                                    .foregroundStyle(.secondary)
                                Text(peer)
                                    .font(.callout.monospaced())
                                Spacer()
                                Button("删除", role: .destructive) {
                                    appState.removeLANPeer(peer)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Toggle("每轮测速结束后自动合并同步", isOn: $appState.config.lanAutoSyncAfterRound)
                    .onChange(of: appState.config.lanAutoSyncAfterRound) { _, _ in
                        appState.applyConfigChange()
                    }

                HStack(spacing: 10) {
                    Button(appState.isSyncingLANPeers ? "同步中…" : "立即同步合并") {
                        appState.syncLANPeersNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appState.isSyncingLANPeers || appState.config.lanSyncPeers.isEmpty)

                    if appState.isSyncingLANPeers {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Spacer()
                }

                if let feedback = appState.lanSyncFeedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedback.contains("失败") || feedback.contains("无效") ? .orange : .secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            appState.startLANPeerDiscovery()
        }
        .onDisappear {
            appState.stopLANPeerDiscovery()
        }
    }

    private func submitManualPeer() {
        if appState.addLANPeer(manualPeerInput) {
            manualPeerInput = ""
        }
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
