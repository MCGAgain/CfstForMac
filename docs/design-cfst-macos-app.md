# CFSpeedPool — 原生 macOS Cloudflare 优选 IP 循环测速应用设计文档

> **文档用途**：本设计文档面向后续实现 Agent / 开发者，完整定义产品目标、技术约束、已验证的 macOS TUN 绕过方案、核心算法、架构设计与验收标准，可直接用于拆解开发计划并实现。

---

## 1. 背景与目标（Intent & Why）

用户长期在两台 Mac（Apple Silicon / arm64）上使用 Cloudflare 优选 IP（原使用 `XIU2/CloudflareSpeedTest` 命令行工具 `cfst`），存在两个核心痛点：

1. **与常驻代理 + TUN 模式冲突**：主力 Mac 长期开启 v2rayN（macOS 版）及 TUN 模式。v2rayN macOS 版不支持按进程名分流（其规则界面明确仅支持 Linux/Windows 进程规则），且不能将 Cloudflare 全量 IP 段加入直连（会导致日常访问套 CF 的外网无法走代理），导致每次跑 `cfst` 必须手动关闭代理与 TUN。
2. **单次随机抽样效率低、缺乏长期沉淀**：原版 `cfst` 为一次性命令行工具，每次仅从每个 `/24` 随机测 1 个 IP，难以单次命中优质 IP，且缺乏持续优胜劣汰的缓冲池机制。

### 核心目标（Goals）
- **零侵入绕过 TUN 直连测速**：在不修改 v2rayN 任何规则、不关闭 TUN、不需要 `sudo` 权限的前提下，App 仅将自身测速流量绑定至物理网卡直连，本机其余所有应用 100% 照常走代理。
- **循环采样 + Top-N 综合排序缓冲池**：持续循环测速，按“延迟 + 下载速度 + 丢包率”综合评分维护固定容量（默认 100 条）的优质 IP 池，自动淘汰尾部较慢 IP。
- **防“僵尸高分 IP”霸榜**：支持对池内旧 IP 定期复测与滑动平均更新，适应晚高峰与日常线路波动。
- **纯 Swift 原生 macOS 体验**：零外部二进制依赖，通过 SwiftPM 编译并打包为独立 `.app`，采用 Apple 原生 SwiftUI 控件（原生多列排序 `Table`、工具栏、多 Tab `Settings` 窗口、标准 macOS 窗口生命周期），两台 Mac 均可直接运行。

### 非目标与反目标（Non-Goals & Anti-Goals）
- **不做自动修改 `/etc/hosts`**（v1 默认决策）：避免引入管理员提权/授权弹窗与系统文件破坏风险，通过一键复制、导出 CSV/TXT 满足消费需求。
- **不修改系统路由表或代理客户端配置**：绝不写入 `route`、不修改 v2rayN 配置文件。
- **反目标 — 污染缓冲池**：绝不允许在测速流量误走代理（如网卡绑定失效）时将代理节点测出的假数据写入 Top-100 池。
- **反目标 — 带宽互抢**：不在同一台机器内并发跑多个下载测速任务（下载测速必须串行）；也不鼓励同一宽带下两台 Mac 同时挂机下载测速（通过可选的局域网只读共享满足双机使用）。

---

## 2. 技术方案对比与选型（Approaches）

| 方案 | 描述 | 优缺点与取舍 | 结论 |
|------|------|--------------|------|
| 方案 A：外层脚本 + 副机直连 | 复用原版 `cfst`，在不开 TUN 的副机跑循环脚本 | 实现快，但主力 Mac 开 TUN 时无法运行 | 未采用 |
| 方案 B1：SwiftUI + 内嵌改版 Go `cfst` | 改开源 `cfst` 加网卡绑定并打进 `.app` 资源目录 | 需跨语言维护 Go + Swift 两套代码，单 IP 复测与实时进度/取消控制较粗糙 | 未采用 |
| **方案 B2：纯 Swift 原生一体应用** | **全栈 Swift 6 + SwiftUI + 底层物理网卡绑定测速引擎** | **零外部依赖、单 `.app` 极轻量、进度/取消丝滑、支持精准单 IP 复测与原生 macOS 交互** | **最终选定** |

---

## 3. 环境约束与已验证的关键技术事实（Constraints & Verified Spike）

### 运行与构建环境
- **目标平台**：macOS 14.0+（本机已验证环境：`arm64-apple-macosx27.4.0`，`Apple Swift 6.4.4`，`Xcode 27.3`）。
- **依赖约束**：纯 Swift 标准库 + Apple 系统框架（`SwiftUI`、`Foundation`、`Network`、`SystemConfiguration`、`Darwin`），零第三方包依赖。
- **构建与打包形态**：采用 **SwiftPM（`CFSpeedPool/Package.swift`）+ `CFSpeedPool/build_app.sh`** 构建并组装为**非沙盒（Unsandboxed）、Ad-hoc 签名（`codesign --force --deep --sign -`）的 `CFSpeedPool.app`**，无需 Xcode 工程文件与开发者证书即可一键编译运行。
- **文件描述符上限**：macOS GUI 进程默认 `RLIMIT_NOFILE` 软限制为 `256`，并发测速极易触发 `EMFILE`。App 启动时必须调用 `getrlimit`/`setrlimit(RLIMIT_NOFILE, ...)` 将软限制提升至 `4096`（不超过当前 `rlim_max`）。

### 关键技术验证：macOS 下绕过 v2rayN TUN（已实测通过）
在开启 v2rayN + sing-box TUN 的实机环境下，系统路由状态为：
- `utunX`（如 `utun8`）接管了 `0/1`、`128.0/1` 全局流量；
- 物理网卡（本机为 `en1`，另一台 Mac 可能为 `en0`）依然保留自身的默认网关路由（如 `default 192.168.88.1 UGScg en1`）。

**实测踩坑与结论（实现 Agent 务必严格遵守）**：
1. **`bind()` 源 IP 无效**：`curl --interface en1` 仅绑定源 IP，数据包仍会被路由至 `utun8` 并超时失败。
2. **标准 `URLSession` 无效**：`URLSession` 不支持指定 `IP_BOUND_IF` 或 `NWInterface`，会受系统代理环境变量及 TUN 路由影响。
3. **`IP_BOUND_IF` / `NWParameters.requiredInterface` 实测有效**：
   - 未绑定直连（走 v2rayN TUN）：出口 `ip=198.44.63.140 / colo=LAX / loc=US`。
   - 绑定物理网卡 `en1`（`setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, ifaceIndex)`）：出口 `ip=111.55.152.183 / colo=HKG / loc=CN`，全程未修改 v2rayN 任何规则且无需 `sudo`。
4. **完全规避 Fake-IP 干扰**：测速连接直接向目标 IP（如 `104.16.x.x:443`）建连，通过 TLS SNI（`ServerName`）和 HTTP `Host` 请求头传递测速域名，**测速过程不触发系统 DNS 解析**，彻底避开 TUN Fake-IP（`198.18.0.0/15`）问题。

> **Phase 0 TUN 绕过 Spike 门禁（开发完整引擎前的前置硬门槛）**：在实现完整测速引擎之前，必须先运行一个最小验证 Spike，在当前开启 v2rayN TUN 的本机环境下测试 `NWConnection` + `NWParameters.requiredInterface = physicalNWInterface`（必要时配合 `prohibitedInterfaceTypes` 排除虚拟/隧道类型）直连 `104.16.252.175:443` 并请求 `/cdn-cgi/trace`，确认返回 `loc=CN` 与本地物理直连外网 IP；若 `NWParameters.requiredInterface`（含 `prohibitedInterfaceTypes`）仍被 `utun` 劫持，则立即切换为 BSD Socket（`IP_BOUND_IF` / `IPV6_BOUND_IF`）+ TLS（`Security.framework` / `NWProtocolTLS`）方案并完成同样验证。仅在 Phase 0 Spike 通过后方可进入全量引擎开发。

---

## 4. 系统架构设计

```mermaid
flowchart TB
    UI["SwiftUI 原生界面\n(主窗口 Table + Toolbar + Settings)"]
    VM["AppState (@Observable @MainActor)"]
    Sched["LoopScheduler (actor)\n循环调度 / 冷却 / 定期复测编排"]
    Engine["SpeedTestEngine (actor)\n1. 出口直连校验\n2. 并发 TCPing/HTTPing\n3. 串行 HTTPS 下载测速"]
    Net["BoundNetworkClient\n物理网卡自动探测 + requiredInterface / IP_BOUND_IF"]
    Pool["IPPoolStore (actor)\nTop-N 缓冲池 / 综合评分 / EMA 更新 / JSON 持久化"]
    Source["IPSourceManager\n内置官方 CIDR / 在线刷新 / 导入文件或 URL"]
    LAN["LANShareServer (可选, NWListener)\n只读局域网共享 /pool.json & /pool.csv"]

    UI <--> VM
    VM --> Sched
    VM --> Source
    VM --> LAN
    Sched --> Engine
    Sched --> Pool
    Engine --> Net
    LAN --> Pool
```

---

## 5. 核心模块详细设计

### 5.1 物理网卡自动探测（`InterfaceDetector`）
- 枚举系统活动网卡（使用 `NWPathMonitor` / `getifaddrs` + `SCDynamicStore` 查主服务接口）。
- 过滤虚拟/非物理接口：`lo*`、`utun*`、`awdl*`、`llw*`、`bridge*`、`ap*`、`anpi*`、`gif*`、`stf*`。
- 筛选拥有有效 IPv4（非 `169.254.x.x`）且状态为 `UP & RUNNING` 的物理接口（通常是 `en0` 或 `en1`），优先选择系统主路由对应的物理接口。
- UI 设置页提供下拉菜单支持手动切换网卡或选择「自动检测」。

### 5.2 开测前防走代理校验（Pre-flight Check）
- 每次启动循环（及网卡切换后），通过 `BoundNetworkClient` 向已知 Cloudflare IP（如 `104.16.252.175:443`，`SNI=www.cloudflare.com`，`Host=www.cloudflare.com`）发起 `GET /cdn-cgi/trace`。
- 解析返回字段：`ip`（外网出口 IP）、`loc`（国家/地区码，如 `CN`）、`colo`（Cloudflare 节点码，如 `HKG`）。
- 顶部状态栏实时展示：`en1 · 直连 CN · 111.55.x.x`。
- **安全拦截**：若 `loc != 预期直连地区`（默认 `CN`，可在设置中关闭或修改，方便海外用户），弹窗/横幅警告“检测到流量可能正在走代理”，暂停自动测速，防止污染缓冲池。

### 5.3 IP 池来源管理（`IPSourceManager`）
- **内置默认**：打包 `Sources/CFSpeedPoolCore/Resources/default_ips.txt` 的 25 个 Cloudflare 官方 IPv4 CIDR。
- **一键在线刷新**：支持通过直连或系统网络从 `https://www.cloudflare.com/ips-v4`（及可选 `ips-v6`）拉取最新官方段。
- **自定义扩展**：支持导入本地 `.txt` 文件、手动粘贴 CIDR/单 IP、或填写远程文本订阅 URL（兼容社区反代 IP 池）。
- **抽样策略**：解析所有启用的 CIDR，默认按每个 `/24` 子网随机抽取 1 个 IP（避免固定命中 `.1` 或 `.0`/`.255` 广播地址，主机位随机取 `1...254`）；若单条输入为单个 IP（`/32`）或小于 `/24` 则直接纳入。提供可配置的**每轮 `/24` 抽样上限**（默认 `300`，可调至全量扫描），当展开后的 `/24` 子网总数超过上限时，每轮从中随机采样指定数量的子网，兼顾单轮响应速度与多轮累计覆盖率。

### 5.4 两阶段测速引擎（`SpeedTestEngine`）

#### 阶段一：高并发延迟与丢包测速
- **协议模式**：默认 **TCPing**（建立 TCP 连接至指定端口默认 `443` 的握手耗时），可选 **HTTPing**（TLS 握手 + `HEAD` 请求测速 URL 并校验状态码 200/301/302 + 提前提取 `CF-Ray` 地区码）。
- **并发控制**：App 启动阶段先将 `RLIMIT_NOFILE` 软限制提升至 `4096`（规避 macOS GUI 进程默认 `256` FD 导致的 `EMFILE` 错误）；阶段一使用 Swift `withTaskGroup` 限制最大并发数（默认 `150`，可调 `50~500`），确保连接及时关闭与资源可控。
- **单 IP 探测**：默认探测 `4` 次，单次超时 `1500ms`，计算：
  - `sent`, `received`, `lossRate = (sent - received) / sent`
  - `avgLatencyMs`（仅统计成功探测的均值）
- **硬过滤**：丢弃 `lossRate > maxLossRate`（默认 `0.0`）、`avgLatencyMs > maxLatencyMs`（默认 `250ms`）或 `avgLatencyMs < minLatencyMs`（默认 `0ms`）的 IP。
- 按 `(lossRate ASC, avgLatencyMs ASC)` 排序，取前 `downloadCount` 个（默认 `10` 个）进入阶段二。

#### 阶段二：串行真实下载测速
- **严格串行执行**（同时只测 1 个 IP），防止多个下载流互抢本机带宽导致测速失真。
- 通过 `BoundNetworkClient` 连接目标 `IP:port`，TLS `ServerName = testURL.host`，发送 HTTP/1.1 请求：
  ```http
  GET <testURL.path> HTTP/1.1
  Host: <testURL.host>
  User-Agent: Mozilla/5.0
  Connection: close
  ```
- **同 IP HTTP 301/302 重定向跟随**：若测速 URL 返回 `301`/`302` 且携带 `Location`，支持最多跟随 **3 跳**；每跳按新 URL 更新请求路径、HTTP `Host` 头与 TLS SNI（`ServerName`），但**底层仍直接连接当前被测目标 IP（不触发系统 DNS 解析）**，防止重定向后走 DNS/Fake-IP 偏离目标 IP。
- **Chunked Transfer-Encoding 处理**：若响应头包含 `Transfer-Encoding: chunked`，正确解析 chunk 大小与边界，仅计入实际负载字节数并在遇到终止块（`0\r\n\r\n`）时正常结束读取，兼容各类 CDN / Workers / 反代节点。
- 从响应头提取 `CF-Ray`（格式如 `8f1234567890abcd-HKG`，取 `-` 后三位即机房码 `HKG`），支持可选的 `colo` 白名单过滤（如仅保留 `HKG,NRT,SJC`）。
- 持续读取响应体流，到达 `downloadDuration`（默认 `8s`，可调 `5~15s`）或数据读完时立即关闭连接：
  - 计算 `speedMBps = Double(bytesReceived) / elapsedSeconds / 1_048_576.0`。
  - **早停优化**：若前 3 秒累计速度低于 `0.05 MB/s`（卡死/限速严重），提前中止该 IP 的下载测速，节省时间。
- **测速 URL 配置**：默认测速地址设为 `https://speed.cloudflare.com/__down?bytes=50000000`（同时完全兼容 `https://cf.xiu2.xyz/url` 等带重定向的地址），并在设置页醒目提示用户可填写自建 Workers/Pages 地址以防公共源限流。

### 5.5 Top-N 缓冲池、综合评分与防僵尸复测（`IPPoolStore` & `LoopScheduler`）

#### 数据模型（`PoolEntry`）
```swift
struct PoolEntry: Codable, Identifiable, Hashable {
    var id: String { ip }
    let ip: String
    var port: Int
    var colo: String                  // 如 "HKG", "SJC", "N/A"
    var avgLatencyMs: Double          // 当前有效延迟（EMA 平滑后）
    var downloadSpeedMBps: Double     // 当前有效速度（EMA 平滑后）
    var lossRate: Double              // 0.0 ~ 1.0
    var lastRawLatencyMs: Double      // 最近一次实测延迟
    var lastRawSpeedMBps: Double      // 最近一次实测速度
    var score: Double                 // 0 ~ 100 综合分
    var testCount: Int                // 累计测速次数
    var consecutiveFailures: Int      // 连续复测失败次数
    var firstSeenAt: Date
    var lastTestedAt: Date
    var isPinned: Bool                // 用户手动置顶保护（不被容量淘汰）
}
```

#### 综合评分公式（0 ~ 100）
用户通过一个直观滑块调节 `speedWeight`（默认 `0.65`，范围 `0.0 ~ 1.0`，`latencyWeight = 1.0 - speedWeight`）：
- **速度分**（归一化到 `0...1`）：
  $$\text{speedNorm} = \min\left(\frac{\text{downloadSpeedMBps}}{\text{speedReferenceMBps}}, 1.0\right)$$
  （`speedReferenceMBps` 默认采用自适应基准：`max(当前池内 P90, 2.0) MB/s`，亦支持在设置中手动覆盖固定参考值；将下限设为 `2.0 MB/s` 可确保低速宽带或晚高峰时段不同 IP 仍在 0~100 区间保持清晰区分度）
- **延迟分**（归一化到 `0...1`）：
  $$\text{latencyNorm} = \max\left(0.0, 1.0 - \frac{\text{avgLatencyMs}}{\text{maxLatencyMs}}\right)$$
- **丢包惩罚系数**：
  $$\text{lossFactor} = \max(0.0, 1.0 - 2.0 \times \text{lossRate})$$
- **最终综合分**：
  $$\text{score} = 100 \times (\text{speedWeight} \times \text{speedNorm} + \text{latencyWeight} \times \text{latencyNorm}) \times \text{lossFactor}$$

#### 合并、淘汰与定期复测策略
1. **合并更新**：
   - 新 IP：直接加入池中（`testCount = 1`）。
   - 已有 IP：用指数滑动平均（EMA）更新，新测结果权重更高以快速反映当前网络状况：
     - `avgLatencyMs = 0.65 * newLatency + 0.35 * oldLatency`
     - `downloadSpeedMBps = 0.65 * newSpeed + 0.35 * oldSpeed`
     - `consecutiveFailures = 0`，更新 `lastTestedAt` 和 `testCount += 1`。
2. **定容淘汰**：
   - 每次合并后重算所有条目 `score`，按 `score` 降序排列。
   - 保留所有 `isPinned == true` 的条目 + 剩余条目按分数补齐至 `poolCapacity`（默认 `100`），超出部分直接剔除。
3. **定期复测（防凌晨高分僵尸 IP 霸榜）**：
   - `LoopScheduler` 每跑完 `reverifyEveryNRounds` 轮（默认 `3` 轮）随机探索，自动插入 1 轮**池内复测**：
   - 从池中挑选 `lastTestedAt` 最久远（或超过 `staleHours` 默认 `2` 小时未测）的前 `10` 个 IP，直接执行 Stage 1 + Stage 2 复测。
   - 若复测成功：EMA 更新并重排；若复测失败（超时/100% 丢包/下载为 0）：`consecutiveFailures += 1`，并将当前速度折半计入；连续失败 `>= 2` 次（且未置顶）直接移出池子。
4. **轮次冷却**：每轮结束后休眠可配置的冷却时间（默认 `120` 秒，避免长期满载宽带或触发测速源限流）。
5. **持久化**：每次池变更后原子写入 `~/Library/Application Support/CFSpeedPool/pool.json`（临时文件写完后 `replaceItemAt`），程序退出或意外重启不丢数据。

---

## 6. 原生 macOS UI 设计（SwiftUI）

遵循 macOS 人机交互指南，使用纯原生控件，避免“网页套壳感”：

### 6.1 主窗口布局
- **顶部 Toolbar**：
  - 左侧：开始 / 暂停循环按钮（带状态动画）、立即复测池内旧 IP 按钮。
  - 中间：直连状态胶囊（绿点 `en1 · 直连 CN · 111.55.x.x`；若异常则红点提示）+ 当前阶段进度（如 `第 12 轮 · 下载测速 4/10`）。
  - 右侧：搜索框（按 IP / 地区码过滤）、导出按钮（导出 CSV / 纯 IP TXT / 前 N 条）。
- **主体内容区（原生 `Table`）**：
  - 列定义（全部支持点击表头原生排序）：
    1. `#`（排名 / 置顶图标）
    2. `IP 地址`（等宽数字字体 `.monospacedDigit()`）
    3. `综合分`（带紧凑进度条或着色胶囊）
    4. `下载速度 (MB/s)`
    5. `平均延迟 (ms)`
    6. `丢包率`
    7. `机房`（如 `HKG`）
    8. `测速次数`
    9. `最后更新`（相对时间，如 `3 分钟前`）
  - **行交互**：双击复制 IP；右键菜单支持「复制 IP」「复制 IP:端口」「立即单独复测」「置顶/取消置顶」「移出缓冲池」。
- **底部状态栏**：池容量状态（如 `缓冲池 87 / 100`）、今日已完成轮次、下一轮倒计时。

### 6.2 窗口生命周期与防休眠
- **无后台常驻 / 无 `MenuBarExtra`**：采用标准单主窗口 macOS 应用生命周期（通过 `NSApplicationDelegate` 返回 `applicationShouldTerminateAfterLastWindowClosed = true`）。
- **优雅退出清理**：当用户关闭主窗口或退出应用时，立即取消正在运行的测速与调度任务、将内存中的缓冲池原子落盘至 `pool.json`、若 `LANShareServer` 正在运行则关闭监听端口，清理完成后正常终止进程。
- **防 App Nap（仅活跃运行期）**：仅在主窗口打开且循环测速处于活跃运行状态时，通过 `ProcessInfo.processInfo.beginActivity` 申请防 App Nap 活动令牌，避免 macOS 节流后台计时器与网络任务；当循环暂停、停止或窗口关闭时立即调用 `endActivity` 释放。

### 6.3 设置窗口（`Settings` Scene，分 Tab）
1. **网络与测速**：物理网卡选择、预期直连国家码、测速 URL（默认 `https://speed.cloudflare.com/__down?bytes=50000000`，带一键测试按钮）、每轮 `/24` 抽样上限（默认 `300`，可调至全量扫描）、并发数、下载时长、轮次冷却时间。
2. **缓冲池与评分**：缓冲容量 `N`（默认 100）、延迟上限/丢包上限/速度下限、速度↔延迟权重滑块、速度参考基准（默认自适应 `max(P90, 2.0) MB/s` 或手动覆盖）、复测周期设置。
3. **IP 源管理**：官方段一键在线刷新、本地 `.txt` 导入、自定义 CIDR 文本框、机房地区码过滤（如 `HKG,NRT`）。
4. **局域网共享（可选，默认关闭）**：开启后通过 `NWListener` 在本地端口（默认 `18080`）提供只读 HTTP 接口（`GET /pool.json`、`GET /pool.csv`、`GET /best.txt`），并显示本机局域网地址，方便第二台 Mac 直接拉取结果而无需重复占带宽测速。

---

## 7. 推荐工程结构（SwiftPM + `.app` 打包脚本）

采用 **SwiftPM（`CFSpeedPool/Package.swift`）+ `CFSpeedPool/build_app.sh`** 工程形态，`build_app.sh` 负责 `swift build -c release`、组装 `CFSpeedPool.app/Contents/{MacOS,Resources,Info.plist}` 并执行非沙盒 Ad-hoc 签名（`codesign --force --deep --sign -`），目录清晰解耦：

```text
CFSpeedPool/
├── Package.swift                 # SwiftPM 清单（macOS 14+, Swift 6, 零第三方依赖）
├── build_app.sh                  # 编译并打包非沙盒、Ad-hoc 签名的 CFSpeedPool.app
└── Sources/CFSpeedPool/
    ├── CFSpeedPoolApp.swift      # @main 入口、WindowGroup、Settings、AppDelegate 生命周期与 RLIMIT_NOFILE
    ├── Models/
    │   ├── PoolEntry.swift       # 缓冲池条目模型与综合评分计算
    │   ├── AppConfig.swift       # 配置项模型与持久化
    │   └── TestProgress.swift    # 实时状态与进度枚举
    ├── Networking/
    │   ├── InterfaceDetector.swift   # 物理网卡枚举与主接口识别
    │   ├── BoundNetworkClient.swift  # requiredInterface / IP_BOUND_IF 直连封装
    │   ├── DirectCheckService.swift  # /cdn-cgi/trace 出口防走代理校验
    │   └── SpeedTestEngine.swift     # 阶段一 TCPing/HTTPing + 阶段二串行下载测速（含同 IP 重定向与 chunked 解码）
    ├── Core/
    │   ├── CIDRParser.swift          # IPv4/IPv6 CIDR 解析与 /24 随机抽样（支持每轮上限）
    │   ├── IPSourceManager.swift     # 内置/在线刷新/自定义 IP 源管理
    │   ├── IPPoolStore.swift         # Top-N 缓冲池、EMA 更新、淘汰与原子持久化
    │   ├── LoopScheduler.swift       # 循环探索 + 定期复测 + 冷却 + ProcessInfo 防 App Nap
    │   └── LANShareServer.swift      # 可选轻量局域网只读 HTTP 服务 (NWListener)
    ├── ViewModels/
    │   └── AppState.swift            # @Observable @MainActor 聚合状态供 UI 绑定
    ├── Views/
    │   ├── MainWindowView.swift      # 主窗口 + Toolbar + 原生 Table
    │   └── SettingsView.swift        # 多 Tab 原生设置页
    └── Resources/
        └── default_ips.txt           # 默认内置 Cloudflare 官方 IPv4 段
```

---

## 8. 开发者自行决断项（Left to the Builder）

以下细节未锁死，交由实现 Agent 按 Swift 6 / macOS 最佳实践自行决断：
- `BoundNetworkClient` 具体选用 `NWConnection`（`NWParameters.requiredInterface` + 必要时 `prohibitedInterfaceTypes`）还是 BSD Socket（`IP_BOUND_IF`）+ TLS，**前提是必须通过 Phase 0 Spike 与第 9 节的 TUN 绕过实机验收**。
- 图标与配色细节（遵循 macOS 原生系统语义色与 SF Symbols，天然适配浅色/深色模式）。

---

## 9. 验收标准（Acceptance Criteria）

实现完成后，必须在开启 v2rayN + TUN 的 macOS 环境下逐项验证：

1. **TUN 绕过验证**：开启 v2rayN TUN 且不改任何规则，启动 App 的直连校验，顶部状态栏必须显示本地直连 IP 与 `loc=CN`（与代理节点 IP 不同）；同时浏览器/终端正常走代理不受影响。
2. **两阶段测速验证**：完成至少 1 轮完整测速，能正确产出有效延迟（ms）、下载速度（MB/s）与 `CF-Ray` 机房码（如 `HKG`），且下载测速期间并发数为 1。
3. **Top-N 淘汰与持久化验证**：设置小容量（如 `N = 5`）跑 2 轮，确认池大小不超过 5、尾部低分被淘汰、置顶项不被淘汰；退出重启 App 后数据完整恢复。
4. **复测更新验证**：手动触发单 IP 复测与自动过期复测，确认 `testCount` 递增、`lastTestedAt` 更新、分数按 EMA 刷新。
5. **原生交互与标准窗口生命周期**：表格支持多列排序、搜索过滤、右键复制与 CSV 导出；关闭主窗口后能干净取消运行中的测速任务、原子落盘 `pool.json`、停止 `LANShareServer`（若已开启）并正常退出应用（无后台残留进程）。
6. **单元测试**：覆盖 `CIDRParser`（边界 `/24`、`/12`、`/32`）、评分公式与排序、`IPPoolStore` 淘汰/置顶/EMA 逻辑。
