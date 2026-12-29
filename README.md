# CFSpeedPool (CfstForMac)

原生 macOS Cloudflare 优选 IP 持续测速池应用，使用 **Swift 6 + SwiftUI** 构建，**零第三方依赖**，面向 **macOS 14+（Apple Silicon / arm64）**。

## 核心特性

- **零侵入绕过代理（v2rayN / sing-box TUN 与系统代理）**
  - 基于 Apple `Network.framework`：`NWParameters.requiredInterface` 绑定直连物理网卡（如 `en0` / `en1`）+ `preferNoProxies = true` + `prohibitedInterfaceTypes = [.other]`，主动绕开 `utun` 虚拟网卡与系统 HTTP/SOCKS 代理。
  - 无需 `sudo` 提权，无需修改任何代理客户端的分流规则或关闭代理。
- **测速前 `/cdn-cgi/trace` 防代理污染预检**
  - 每轮测速前通过绑定直连网卡的探测通道请求 `/cdn-cgi/trace`，校验真实出口链路与直连状态，防止在代理未绕过或网络异常时污染优选池。
- **两级国家/地区机房筛选与阶段一预筛选**
  - 内置常见国家与细分区域 Cloudflare 机房三字码及中文城市映射（如 `LAX · 洛杉矶`、`NRT · 东京成田`），支持在设置中按国家 → 细分区域多选，并可补充自定义三字码。
  - 默认预置「美国西部」（洛杉矶 VPS 推荐），开启地区筛选后阶段一将自动通过 HTTPing 预筛选目标机房，提前淘汰非目标区域节点，避免无效的阶段二下载测速。
- **两阶段流水线测速引擎**
  - **阶段一（并发延迟筛选）**：高并发 TCPing / HTTPing 探测，快速筛出低延迟、低丢包候选节点。
  - **阶段二（严格串行下载测速）**：逐个节点独占带宽测试真实下载吞吐，支持**同 IP 重定向跟随**（保持目标 IP 不变）并自动解析 `CF-Ray` 响应头识别数据中心（Colo）。
- **Top-N 优选 IP 池管理**
  - 采用 **EMA（指数移动平均）综合评分** 持续维护高质量优选池。
  - 支持节点置顶（Pinning）与过期节点自动复检（Stale Reverify），自动淘汰劣化 IP。
  - 对齐 `cfst` 默认参数（延迟/吞吐/采样配置），并加入防提前复测与防误杀优化，避免优质节点被偶发波动误淘汰。
- **双机局域网共享与自动合并**
  - 手动开启后可在局域网内提供只读 HTTP 接口，方便路由器或其他终端订阅：
    - `/pool.json` — 完整优选池 JSON 数据
    - `/pool.csv` — 优选池 CSV 表格
    - `/best.txt` — 最优 IP 文本列表
  - 支持局域网双机/多机共享合并：Bonjour 自动发现对端 + 手动填写对端地址，绕过 TUN 直连拉取对端池，按时间戳幂等合并并在容量溢出时优中选优，每轮测速结束后自动同步。
- **全量可编辑设置与端口预设**
  - 所有测速与池管理参数均支持键盘直接输入微调，内置 Cloudflare 常用 HTTPS 端口一键预设（`443 / 2053 / 2083 / 2087 / 2096 / 8443`）。
- **标准 macOS 窗口生命周期**
  - 关闭主窗口即自动取消所有进行中的测速任务、持久化保存优选池数据并完全退出应用，无静默后台驻留。

## 下载与运行

1. 前往 [Releases](https://github.com/MCGAgain/CfstForMac/releases) 下载 `CFSpeedPool-v1.2.0-arm64.zip` 并解压得到 `CFSpeedPool.app`。
2. 将 `CFSpeedPool.app` 拖入 `/Applications`（或任意目录）。
3. 本应用采用 **Ad-hoc 签名**（未经过 Apple Developer 公证）。首次打开前，如遇到 macOS Gatekeeper 提示“无法验证开发者”或“已损坏”，请在终端执行以下命令移除隔离属性后再打开：

```bash
xattr -dr com.apple.quarantine /Applications/CFSpeedPool.app
```

> 系统要求：macOS 14.0 (Sonoma) 及以上，Apple Silicon (arm64)。

## 从源码构建与测试

需要安装 Xcode 16+ 或 Swift 6.0+ 工具链（macOS 14+ / arm64）。

```bash
# 运行全部单元测试
swift test

# 构建 Release 版本并打包签名 dist/CFSpeedPool.app
./build_app.sh
```

构建完成后，应用包位于 `dist/CFSpeedPool.app`。

## 设计文档

详细架构与核心模块设计请参阅 [docs/design-cfst-macos-app.md](docs/design-cfst-macos-app.md)。
