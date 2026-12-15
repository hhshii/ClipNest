# 剪存（ClipNest）架构与技术方案

> 目标：打造一款**比 Apple Handoff 更快、更稳**的 Mac ⇄ iPhone 跨端剪贴板应用，兼顾 iOS 生态下的快捷收录、键盘秒贴与隐私安全。

---

## 1. 核心设计原则

1. **推送优先，拒绝“粘贴时转圈”**
   Apple Universal Clipboard（Handoff）采用「粘贴时临时蓝牙发现 + AWDL 握手拉取」机制，导致 1~5 秒卡顿甚至超时。剪存改为**复制即推送 + 端侧预缓存**，取出时毫秒级本地命中。
2. **三层传输互补，职责分离**
   - **LAN 直连（Bonjour / Network.framework）**：同 Wi-Fi 下 10~50ms 毫秒级秒传（文字 + 大图），零流量、不出内网。
   - **轻量加密中继（Cloudflare Workers + Durable Objects）**：跨网络（5G / 代理 / 公司隔离网）下 100~300ms 实时推送，中继仅透传密文，支持官方托管或用户自托管。
   - **iCloud（CloudKit）**：全量历史、收藏夹、常用短语的持久化底座与换机恢复，并在未开启中继时作为零配置跨网兜底。
3. **默认端到端加密（E2EE）与免配对密钥同步**
   设备间共享一把 256-bit 对称密钥，存入用户的 **iCloud Keychain**（`kSecAttrSynchronizable = true`）。同一 Apple ID 下的 Mac 与 iPhone 安装后自动共享密钥，无需注册账号、无需扫码配对。
4. **隐私与 App Store 合规优先**
   - 不使用隐藏画中画 / 静默音频保活等违规后台黑科技。
   - 自动识别并忽略来自密码管理器标记的敏感剪贴板类型（如 `org.nspasteboard.ConcealedType`、`org.nspasteboard.TransientType`）。
   - iOS 端优先采用系统免弹窗组件（`PasteButton` / `UIPasteControl`）以及系统扩展入口（App Intents、自定义键盘、Share Extension、Widget）。

---

## 2. 总体架构

```mermaid
flowchart TB
    subgraph Mac["macOS 菜单栏端 (ClipNestMac)"]
        M1["NSPasteboard 后台监听<br/>(500ms 轮询 changeCount)"]
        M2["自动写入系统剪贴板<br/>(接收 iPhone 推送)"]
    end

    subgraph iOS["iOS 端 (ClipNestIOS + Extensions)"]
        I1["主 App (SwiftUI + PasteButton)"]
        I2["自定义键盘 (Keyboard Extension)"]
        I3["分享扩展 (Share Extension)"]
        I4["操作按钮 / 轻点背面 / 控制中心<br/>(App Intents + ControlWidget)"]
    end

    subgraph Core["共享核心库 (Packages/ClipNestCore)"]
        C1["ClipItem 模型 & ContentClassifier"]
        C2["E2EECrypto (AES-GCM 256)<br/>密钥托管于 iCloud Keychain"]
        C3["ClipStore (App Group 共享库)<br/>UUID 幂等去重"]
        C4["SyncCoordinator 统一路由调度"]
    end

    subgraph Transports["三层传输通道 (SyncTransport)"]
        T1["1. LANTransport<br/>Bonjour + TCP/TLS<br/>10~50ms"]
        T2["2. RelayTransport<br/>Cloudflare Workers + DO WebSocket<br/>100~300ms"]
        T3["3. CloudKitTransport<br/>手写 CKDatabase API<br/>历史持久 + 无中继兜底"]
    end

    Mac --> Core
    iOS --> Core
    C4 --> T1
    C4 --> T2
    C4 --> T3
```

---

## 3. 核心数据模型与协议

### 3.1 `ClipItem`（剪贴板条目）

每条记录由源设备生成全局唯一标识，用于多通道到达时的**幂等去重**：

| 字段 | 类型 | 说明 |
| :--- | :--- | :--- |
| `id` | `UUID` | 全局唯一 ID，用于跨通道幂等去重（谁先到用谁） |
| `kind` | `ClipContentKind` | `.text` / `.url` / `.image` / `.color` / `.file` |
| `text` | `String?` | 文本内容、URL 字符串或图片 OCR 文本 |
| `payloadData` | `Data?` | 图片/富文本等二进制载荷（大图可分片或按需懒加载） |
| `contentHash` | `String` | SHA-256 摘要，防止短时间内连续重复写入相同内容 |
| `originDeviceID` | `String` | 来源设备标识（避免回环重新写回自己） |
| `originDeviceName` | `String` | 来源设备名称（如 "MacBook Pro"） |
| `isPinned` | `Bool` | 是否置顶/收藏（自动清理历史时永不删除） |
| `tags` | `[String]` | 自动识别标签（如 `url`、`code`、`color`、`otp`）或自定义标签 |
| `createdAt` | `Date` | 创建时间 |
| `updatedAt` | `Date` | 最后更新时间（用于置顶/标签修改的 LWW 合并） |
| `expiresAt` | `Date?` | 可选自动过期时间 |

### 3.2 `SyncEnvelope`（加密传输信封）

所有离开设备的数据（LAN 与 Relay 通道）均以 `SyncEnvelope` 传输：

```json
{
  "version": 1,
  "messageID": "UUID",
  "roomID": "SHA256(key + 'room')",
  "senderDeviceID": "device-uuid",
  "sentAt": "2026-12-16T00:00:00Z",
  "ciphertext": "<Base64 AES-256-GCM combined(nonce + cipher + tag)>"
}
```

- **密钥派生**：由 iCloud Keychain 中的 32 字节主密钥，通过 HKDF-SHA256 派生出：
  - `encKey`：用于 AES-256-GCM 加解密 `ClipItem` 载荷；
  - `roomID`：用于 Cloudflare Durable Object 路由分组（服务端只看到匿名哈希，无法反推用户身份或内容）。

---

## 4. 三层传输路由与去重策略

### 4.1 发送端（Outbox）

```
本地产生新 ClipItem
  ├── 1. 立即写入本地 ClipStore（App Group 共享容器）
  ├── 2. 实时通道（追求最低延迟）：
  │     ├── 若 LANTransport 已连上对端 → 立即局域网直发（10~50ms）
  │     └── 若 LAN 未连接或发送失败，且启用了 Relay → 走 RelayTransport（100~300ms）
  └── 3. 归档通道（异步后台）：
        └── 若启用了 CloudKit → 异步写入 CloudKit Private Database（用于长期历史与换机恢复）
```

### 4.2 接收端（Inbox）

```
任意通道收到 SyncEnvelope / ClipItem
  ├── 1. 若 originDeviceID == 本机 ID → 直接丢弃（防回环）
  ├── 2. 解密并校验 AES-GCM Tag
  ├── 3. 查询本地 ClipStore：
  │     ├── 已存在相同 id → 按 updatedAt 决定忽略或合并元数据（幂等）
  │     └── 不存在 → 落库 + 通知 UI / 扩展刷新
  └── 4. 平台特化动作：
        ├── macOS：自动写入 NSPasteboard.general（标记防回环，用户直接 Cmd+V）
        └── iOS：更新 App Group 共享库（键盘 / 小组件 / 主 App 立即秒见）
```

---

## 5. iOS 与 macOS 端交互闭环

### 5.1 Mac → iPhone（彻底告别 Handoff 转圈）
1. Mac 端菜单栏常驻，监听 `NSPasteboard.general.changeCount`，自动过滤密码管理器敏感类型（`ConcealedType` / `TransientType`）。
2. 复制发生后，数十毫秒内通过 LAN / Relay 推送。
3. iPhone 端通过任意入口秒取：
   - **自定义键盘（主力）**：呼出瞬间读取共享库并触发一次轻量增量拉取，点选即上屏。
   - **主 App / 桌面交互小组件 / 控制中心**：一键写回系统剪贴板（支持 `localOnly` 与 `expirationDate` 安全选项）。

### 5.2 iPhone → Mac（比 Handoff 更稳更快）
1. iPhone 上通过以下任意方式触发收录并推送：
   - **操作按钮（Action Button）/ 轻点背面（Back Tap）/ 控制中心**（调用 `SaveClipboardIntent`）；
   - **系统分享菜单（Share Extension）**（文字、链接、图片、文件）；
   - **主 App 的 `PasteButton`**（免系统权限弹窗）或前台自动读取（开启系统「允许粘贴」后）；
   - **自定义键盘内的「发送到 Mac」按钮**。
2. Mac 端在后台收到后直接写入系统剪贴板，按 `Cmd+V` 即可粘贴。

---

## 6. Cloudflare Workers + Durable Objects 中继设计

位于 `Relay/` 目录，追求**极简、零状态泄露、几乎零成本**：

- **路由**：`GET /ws?room=<roomID>&device=<deviceID>`，升级为 WebSocket 并路由到对应 `roomID` 的 Durable Object 实例。
- **行为**：
  - 收到某设备发来的加密帧，直接广播给同房间内其他在线设备；
  - 在 Durable Object 内存中保留最近 N 条（例如 20 条，TTL 10 分钟）密文缓存，当 iPhone 切键盘或刚打开 App 连上时，立刻把最近几条密文一次性补发下来，解决 iOS 后台断连问题。
- **隐私保证**：服务端永不接触密钥，只转发与短时缓存在端侧加密后的密文。

---

## 7. 仓库目录规划

```text
clip-nest/
├── docs/
│   └── architecture.md              # 本架构文档
├── Packages/
│   └── ClipNestCore/                # 跨平台共享 Swift Package（Swift 6）
│       ├── Sources/ClipNestCore/
│       │   ├── Models/              # ClipItem, SyncEnvelope
│       │   ├── Crypto/              # E2EECrypto (CryptoKit AES-GCM + HKDF)
│       │   ├── Storage/             # ClipStore, AppGroupConfig
│       │   ├── Sync/                # SyncTransport, SyncCoordinator, LAN/Relay/CloudKit
│       │   └── Detection/           # ContentClassifier (链接清洗/类型识别)
│       └── Tests/ClipNestCoreTests/ # 核心单元测试
├── Apps/
│   ├── ClipNestMac/                 # macOS 菜单栏 App
│   ├── ClipNestIOS/                 # iOS 主 App + App Intents
│   └── Extensions/
│       ├── KeyboardExtension/       # iOS 自定义键盘扩展
│       └── ShareExtension/          # iOS 系统分享扩展
├── Relay/                           # Cloudflare Workers + Durable Objects 中继
└── ClipNest.xcodeproj/              # Xcode 工程（iOS + macOS）
```

---

## 8. 分阶段实施路线

- **Phase 0（当前骨架）**：完成 `ClipNestCore` 核心模型、E2EE 加密、幂等存储、三层路由协调器与单元测试；搭建 macOS/iOS Xcode 工程骨架与 Cloudflare Relay 骨架。
- **Phase 1（局域网毫秒级闭环）**：跑通 `LANTransport`（Bonjour 自动发现 + 长连接帧协议）、iCloud Keychain 自动共享密钥、Mac 菜单栏自动监听 + 写回、iOS 主 App + 自定义键盘 + App Intents。
- **Phase 2（跨网实时中继）**：部署 `Relay/` 到 Cloudflare Workers，接入 `RelayTransport` 重连与离线最近 20 条热缓存补发。
- **Phase 3（CloudKit 历史底座与增强）**：接入 `CloudKitTransport` 异步归档与换机恢复、截图 Vision 离线 OCR、Face ID 隐私分组与敏感内容定时销毁。
