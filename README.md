# 剪存（ClipNest）

一款面向 Apple 生态（macOS ⇄ iOS）的**极速、端到端加密跨端剪贴板应用**，用于替代卡顿不稳定的 Apple Handoff，同时提供 iOS 剪贴板历史、自定义键盘秒贴与常用短语管理。

## 核心特性规划

- **三层互补同步架构**：
  1. **局域网直连（Bonjour）**：同 Wi-Fi 下 10~50ms 毫秒级秒传（文字 & 大图）。
  2. **轻量加密中继（Cloudflare Workers + Durable Objects）**：跨网络（5G / 代理）100~300ms 实时推送，服务端仅透传密文。
  3. **iCloud（CloudKit）**：长期历史、收藏与分组持久同步，支持换机恢复与无中继兜底。
- **默认端到端加密（E2EE）**：使用 CryptoKit（AES-256-GCM + HKDF），密钥通过 iCloud Keychain 自动同步，免扫码配对。
- **iOS 高效入口**：`PasteButton` 免弹窗收录、App Intents（操作按钮 / 轻点背面 / 控制中心）、自定义键盘秒贴、Share Extension。

详细架构与协议设计见 [docs/architecture.md](docs/architecture.md)。

## 同步兼容性与性能验证

- 局域网直连要求两端都支持 TLS-PSK 并使用同一把主密钥。升级后请同步更新其他设备，旧版明文 TCP 连接无法加入。中继仍使用原有的加密信封格式。
- 自托管中继请使用 `wss://` 或 `https://`。明文 `ws://` 和 `http://` 只允许用于本机回环调试。
- [本机回环基准与实测结果](Benchmarks/README.md)分别覆盖短文本、长编码文本、历史热读和新实例首读。计时从连接就绪后开始，实际跨设备体验还受剪贴板轮询、网络和系统调度影响。

## 项目结构

- `Packages/ClipNestCore`：跨 macOS / iOS / Extensions 共享的 Swift 6 核心包（数据模型、E2EE、幂等存储、三层同步路由、内容分类）。
- `Apps/ClipNestMac`：macOS 菜单栏常驻 App（自动监听剪贴板并推送、接收手机推送自动写回）。
- `Apps/ClipNestIOS`：iOS 主 App（历史/收藏列表、`PasteButton`、App Intents）。
- `Apps/Extensions`：iOS 自定义键盘与系统分享扩展骨架。
- `Relay`：Cloudflare Workers + Durable Objects 端到端加密 WebSocket 中继服务。
- `ClipNest.xcodeproj`：Xcode 工程（支持 macOS 与 iOS 模拟器直接构建）。

## 环境要求与快速开始

- macOS 15+ / iOS 18+（当前环境验证基于 Xcode 27.3 / Swift 6.4.4）
- 运行共享核心包单元测试：
  ```bash
  swift test --package-path Packages/ClipNestCore
  ```
- 使用 Xcode 打开工程：
  ```bash
  open ClipNest.xcodeproj
  ```
  > 首次真机调试时，请在 Xcode 的 Signing & Capabilities 中选择你的 Apple Development Team，并配置 App Group、iCloud Keychain 与 CloudKit Container。
