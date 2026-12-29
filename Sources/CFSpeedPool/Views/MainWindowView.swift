import CFSpeedPoolCore
import SwiftUI

struct MainWindowView: View {
    @Bindable var appState: AppState
    @State private var showClearPoolConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if let warning = warningBannerInfo {
                WarningBannerView(
                    title: warning.title,
                    detail: warning.detail,
                    isCritical: warning.isCritical,
                    onRetry: {
                        Task { await appState.runDirectCheck() }
                    }
                )
            }

            if let rateLimitWarning = appState.progress.rateLimitWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(rateLimitWarning)
                        .font(.callout)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.14))
                Divider()
            }

            if let errorMessage = appState.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.callout)
                        .lineLimit(2)
                    Spacer()
                    Button("关闭") {
                        appState.errorMessage = nil
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.12))
                Divider()
            }

            mainContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            BottomStatusBarView(appState: appState)
        }
        .searchable(
            text: $appState.searchText,
            placement: .toolbar,
            prompt: "搜索 IP、机房码或城市"
        )
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    appState.toggleStartPause()
                } label: {
                    Label(
                        appState.isReverifyingManual
                            ? "停止复测"
                            : (appState.isLoopRunning ? "暂停测速" : "开始测速"),
                        systemImage: (appState.isLoopRunning || appState.isReverifyingManual)
                            ? "pause.fill"
                            : "play.fill"
                    )
                }
                .help(
                    appState.isReverifyingManual
                        ? "停止当前全池分批复测"
                        : (appState.isLoopRunning ? "暂停循环测速" : "开始通过物理网卡直连循环测速")
                )

                Button {
                    appState.triggerReverifyNow()
                } label: {
                    Label("立即复测", systemImage: "arrow.clockwise")
                }
                .disabled(appState.entries.isEmpty || appState.isReverifyingManual)
                .help("按每批 \(appState.config.reverifyBatchSize) 个、间隔 \(appState.config.roundCooldownSec)s 复测缓冲池内全部 IP")
            }

            ToolbarItem(placement: .principal) {
                HStack(spacing: 10) {
                    DirectStatusCapsuleView(status: appState.directCheckStatus) {
                        Task { await appState.runDirectCheck() }
                    }

                    if let phaseText = phaseSummaryText {
                        Text(phaseText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if !appState.config.lanSyncPeers.isEmpty {
                    Button {
                        appState.syncLANPeersNow()
                    } label: {
                        Label(
                            appState.isSyncingLANPeers ? "同步中…" : "同步合并对端",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .disabled(appState.isSyncingLANPeers)
                    .help("从已配置的 \(appState.config.lanSyncPeers.count) 个局域网对端拉取并合并优选 IP")
                }

                Button {
                    showClearPoolConfirmation = true
                } label: {
                    Label("清空缓冲池", systemImage: "trash")
                }
                .disabled(appState.entries.isEmpty)
                .help("清空缓冲池")

                Menu {
                    Button("导出全部 CSV…") {
                        appState.exportCSV()
                    }
                    Button("导出全部 IP (TXT)…") {
                        appState.exportTXT(topN: nil)
                    }
                    Button("导出前 10 IP (TXT)…") {
                        appState.exportTXT(topN: 10)
                    }
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .disabled(appState.entries.isEmpty)
                .help("导出优选 IP 缓冲池")
            }
        }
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

    @ViewBuilder
    private var mainContent: some View {
        if appState.entries.isEmpty {
            ContentUnavailableView {
                Label("暂无优选 IP", systemImage: "network")
            } description: {
                Text("点击左上角「开始测速」启动循环优选，系统将绕过代理 TUN 直连测速并沉淀 Top \(appState.config.poolCapacity) 优质 IP。")
            } actions: {
                Button("开始测速") {
                    appState.toggleStartPause()
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            let ranks = appState.rankByIP
            Table(
                appState.filteredAndSortedEntries,
                selection: $appState.selectedEntryID,
                sortOrder: $appState.sortOrder
            ) {
                TableColumn("#") { entry in
                    HStack(spacing: 4) {
                        Text("\(ranks[entry.ip] ?? 0)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if entry.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .width(min: 44, ideal: 52, max: 68)

                TableColumn("IP 地址", value: \.ip) { entry in
                    Text(entry.ip)
                        .monospacedDigit()
                        .fontWeight(entry.isPinned ? .medium : .regular)
                }
                .width(min: 125, ideal: 145)

                TableColumn("综合分", value: \.score) { entry in
                    ScoreBadgeView(score: entry.score)
                }
                .width(min: 110, ideal: 130)

                TableColumn("下载速度 (MB/s)", value: \.downloadSpeedMBps) { entry in
                    Text(String(format: "%.2f", entry.downloadSpeedMBps))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 105, ideal: 120)

                TableColumn(
                    appState.config.benchmarkMode == .vlessProxy ? "真连接延迟 (ms)" : "平均延迟 (ms)",
                    value: \.avgLatencyMs
                ) { entry in
                    Text(String(format: "%.1f", entry.avgLatencyMs))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 105, ideal: 118)

                TableColumn("丢包率", value: \.lossRate) { entry in
                    Text(String(format: "%.1f%%", entry.lossRate * 100.0))
                        .monospacedDigit()
                        .foregroundStyle(entry.lossRate > 0 ? .orange : .primary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 65, ideal: 76)

                TableColumn("机房", value: \.colo) { entry in
                    Text(ColoDirectory.displayLabel(for: entry.colo))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .width(min: 90, ideal: 115)

                TableColumn("测速次数", value: \.testCount) { entry in
                    Text("\(entry.testCount)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 68, ideal: 78)

                TableColumn("最后更新", value: \.lastTestedAt) { entry in
                    Text(entry.lastTestedAt, style: .relative)
                        .foregroundStyle(.secondary)
                }
                .width(min: 95, ideal: 115)
            }
            .contextMenu(forSelectionType: PoolEntry.ID.self) { selectedIDs in
                if let ip = selectedIDs.first,
                   let entry = appState.entries.first(where: { $0.ip == ip }) {
                    Button("复制 IP") {
                        appState.copyToPasteboard(entry.ip)
                    }
                    Button("复制 IP:端口") {
                        appState.copyToPasteboard("\(entry.ip):\(entry.port)")
                    }
                    Divider()
                    Button("立即单独复测") {
                        appState.reverifySingle(ip: entry.ip)
                    }
                    Button(entry.isPinned ? "取消置顶" : "置顶保护") {
                        appState.togglePin(ip: entry.ip)
                    }
                    Divider()
                    Button("移出缓冲池", role: .destructive) {
                        appState.removeEntry(ip: entry.ip)
                    }
                }
            } primaryAction: { selectedIDs in
                if let ip = selectedIDs.first {
                    appState.copyToPasteboard(ip)
                }
            }
        }
    }

    private var warningBannerInfo: (title: String, detail: String, isCritical: Bool)? {
        switch appState.directCheckStatus {
        case let .proxySuspected(iface, exitIP, country, expected, colo):
            return (
                "检测到流量可能正在走代理，已暂停自动测速",
                "网卡 \(iface) 出口 \(exitIP) 地区为 \(country)（机房 \(colo)），预期直连地区为 \(expected)。请检查网卡选择或关闭防走代理拦截。",
                true
            )
        case let .failed(message):
            return (
                "直连校验失败",
                message,
                false
            )
        case .unchecked, .checking, .direct:
            return nil
        }
    }

    private var phaseSummaryText: String? {
        let round = appState.progress.roundNumber
        switch appState.progress.phase {
        case .idle:
            return appState.progress.statusNote
        case .checkingDirect:
            return "正在校验直连出口…"
        case .sampling:
            return "第 \(round) 轮 · 生成抽样 IP…"
        case let .probing(completed, total):
            return "第 \(round) 轮 · 延迟探测 \(completed)/\(total)"
        case let .downloading(ip, completed, total):
            let verb = appState.config.benchmarkMode == .vlessProxy ? "VLESS 实测" : "下载测速"
            return "第 \(round) 轮 · \(verb) \(completed)/\(total) (\(ip))"
        case let .reverifying(ip, completed, total):
            let label = appState.progress.isManualReverify ? "全池复测" : "过期复测"
            return "\(label) \(completed)/\(total) (\(ip))"
        case let .coolingDown(remaining):
            if appState.progress.isReverifyRound && appState.progress.reverifyRemainingCount > 0 {
                return "复测批次完成 · 冷却 \(remaining)s（剩余 \(appState.progress.reverifyRemainingCount) 个）"
            }
            return "第 \(round) 轮完成 · 冷却 \(remaining)s"
        case .paused:
            if let note = appState.progress.statusNote, !note.isEmpty {
                return note
            }
            return round > 0 ? "已暂停（已完成 \(round) 轮）" : "已暂停"
        case let .error(message):
            return "异常：\(message)"
        }
    }
}

private struct DirectStatusCapsuleView: View {
    let status: DirectCheckStatus
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(labelText)
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("点击重新检测物理网卡直连出口状态")
    }

    private var dotColor: Color {
        switch status {
        case .direct: return .green
        case .checking: return .yellow
        case .proxySuspected: return .red
        case .failed: return .orange
        case .unchecked: return .secondary
        }
    }

    private var labelText: String {
        switch status {
        case .unchecked:
            return "未检测直连"
        case .checking:
            return "正在检测直连…"
        case let .direct(iface, exitIP, country, _):
            return "\(iface) · 直连 \(country) · \(exitIP)"
        case let .proxySuspected(iface, exitIP, country, _, _):
            return "\(iface) · 疑似代理 \(country) · \(exitIP)"
        case .failed:
            return "直连检测失败"
        }
    }
}

private struct WarningBannerView: View {
    let title: String
    let detail: String
    let isCritical: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isCritical ? "exclamationmark.shield.fill" : "wifi.exclamationmark")
                .font(.title3)
                .foregroundStyle(isCritical ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重新检测", action: onRetry)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background((isCritical ? Color.red : Color.orange).opacity(0.1))
        Divider()
    }
}

private struct ScoreBadgeView: View {
    let score: Double

    var body: some View {
        HStack(spacing: 6) {
            ProgressView(value: max(0, min(100, score)), total: 100)
                .progressViewStyle(.linear)
                .tint(scoreColor)
                .frame(width: 48)
            Text(String(format: "%.1f", score))
                .font(.callout.monospacedDigit().weight(.medium))
                .foregroundStyle(scoreColor)
                .frame(minWidth: 36, alignment: .trailing)
        }
    }

    private var scoreColor: Color {
        if score >= 75 { return .green }
        if score >= 50 { return .blue }
        if score >= 30 { return .orange }
        return .secondary
    }
}

private struct BottomStatusBarView: View {
    var appState: AppState

    var body: some View {
        HStack(spacing: 16) {
            Text("缓冲池 \(appState.entries.count) / \(appState.config.poolCapacity)")
                .monospacedDigit()

            Text("已完成轮次：\(appState.progress.roundNumber)")
                .monospacedDigit()

            Label(
                appState.config.benchmarkMode == .vlessProxy ? "VLESS 代理实测" : "直连 HTTP",
                systemImage: appState.config.benchmarkMode == .vlessProxy ? "bolt.shield" : "arrow.down.circle"
            )
            .foregroundStyle(appState.config.benchmarkMode == .vlessProxy ? .blue : .secondary)
            .lineLimit(1)

            if appState.config.maxAutoRounds > 0 {
                Text("限轮 \(appState.progress.sessionRoundsCompleted)/\(appState.config.maxAutoRounds)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Label("地区筛选: \(appState.config.coloFilterSummary)", systemImage: "globe")
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if case let .coolingDown(remaining) = appState.progress.phase {
                Text("下一轮倒计时：\(remaining)s")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if let lanURL = appState.lanShareAddress {
                Label(lanURL, systemImage: "bonjour")
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let toast = appState.statusToast {
                Text(toast)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .font(.caption)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }
}
