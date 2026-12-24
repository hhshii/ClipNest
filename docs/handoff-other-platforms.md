# 交接：非 Apple 平台待修问题

整理于 2026-12-24，基于 `6de51a5`。本轮只改了 macOS、iOS 和共用的 `Packages/ClipNestCore`；下面这些问题在其他平台上，**代码还没有动过**。

除特别注明外，结论都来自读代码，没有在真机上复现。动手前请先确认现状，行号可能已经变化。

| 优先级 | 问题 | 位置 |
| --- | --- | --- |
| P1 | 对端时钟偏快时，中继重连会漏消息 | Go |
| P1 | 清理孤儿文件可能误删刚保存的媒体 | Go、Android、Harmony |
| P1 | 大图经中继到达后没有写入剪贴板，状态却提示“可直接粘贴” | 桌面端 |
| P2 | 换房间后仍沿用旧的中继游标 | Go |
| P2 | 删除时先删文件，数据库写入失败会丢媒体 | Go（其他端需核对） |
| P2 | 前端请求失败时没有反馈，或误报成功 | 桌面端前端 |
| P3 | 样式、对比度、无障碍 | 桌面端前端 |
| P3 | 测试超时、Blob 流边界情况、`OpenURL` 大小写 | Harmony、Relay、桌面端 |

## Go 核心（`Packages/ClipNestCoreGo`）

### P1 中继游标没有按本机时间封顶

- 位置：`coordinator/coordinator.go`，`recordRelaySeenAt`（约 1531 行；1385 行调用，749 行读取）。
- 问题：游标直接取发送方的 `SentAt`。对端时钟快 10 分钟，游标就会跑到未来 10 分钟，断线重连时中继会跳过这段时间内的消息。
- 改法：写入前取 `min(ts, time.Now())`。同一函数里传给 `rt.SetLastSeenSince` 的值也要用封顶后的值。
- 参考：Swift 的 `RelayTransport.recordLastSeenSentAt`。Android 的 `RelayTransport.kt`（约 181 行）和 Harmony 的 `SyncCoordinator.ts`（约 894 行）已经做了封顶，不用改。
- 测试：收到 `SentAt` 在未来的信封后，游标不晚于当前时间。

### P2 换房间后没有重置游标

- 位置：同一文件，`lastRelaySeenAt`（约 178 行）。
- 问题：应用新口令、导入密钥或更换中继地址后，仍带着旧房间的游标去新房间拉取，可能漏掉较早的消息。
- 改法：房间或中继地址变化时清零，或像 Swift 那样按房间保存游标。

### P2 删除顺序

- 位置：`DeleteAndSync`（约 1734 行）。
- 问题：先删媒体文件，再 `Upsert` 墓碑。写库失败时条目还在，但文件已经没了。
- 改法：`Upsert` 成功后再删文件。Android 和 Harmony 的删除流程没有核对，请顺便确认。

## P1 孤儿媒体清理缺少宽限期（Go、Android、Harmony）

保存媒体分两步：先写文件，再把条目写入数据库。清理如果正好发生在两步之间，会把新文件当成孤儿删掉。三个平台的清理函数都没有检查文件时间：

- Go：`store/media_store.go` 的 `PruneOrphans`；由 `coordinator.go` 的 `PruneOrphanMediaFiles`（约 1823 行）调用。
- Android：`storage/MediaFileStore.kt:45` 的 `pruneOrphans`；由 `sync/SyncCoordinator.kt:1221` 调用。
- Harmony：`platform/PreferencesStore.ets:161` 的 `pruneOrphans`；由 `core/SyncCoordinator.ts:1123` 调用。

改法：跳过修改时间在 10 分钟以内的文件。参考 Swift 的 `MediaFileStore.pruneOrphans(keeping:minimumAge:now:)` 和 `MediaFileStoreTests`。

测试：刚写入且未被引用的文件保留，超过 10 分钟的删除，被引用的始终保留。

## 桌面端（`Apps/ClipNestDesktop`）

### P1 大图没有写入剪贴板

- 位置：`internal/service/service.go`，`handleRemoteItem`（约 664 行）和 `handleDiagnostic` 的 `DiagMediaReady` 分支（约 774 行）。
- 问题：超过 384 KiB 的媒体经中继到达时，条目先到，文件稍后才下载完。`handleRemoteItem` 执行时还没有 `LocalMediaFileName`，所以写不进剪贴板。下载完成后只更新了状态文字“远程媒体已解密下载完成，可直接粘贴”，没有补写。
- 改法：在 `handleRemoteItem` 里决定要自动写入但文件未就绪时，记下条目 ID；`DiagMediaReady` 到达后再写一次，成功后才显示“可直接粘贴”，否则显示“已下载，点击条目复制”。等待期间用户若复制了新内容，应放弃补写。
- 参考：macOS `ClipNestMacApp.swift` 的 `pendingAutoWriteMediaSourceByItemID`。

### P3 `OpenURL` 区分大小写

- 位置：同一文件约 542 行。`HTTPS://…` 会被静默忽略。用 `url.Parse` 后比较小写的 scheme，仍只放行 http 和 https。

### P2 前端错误处理（`frontend/src`）

- `App.tsx` 约 82 行：首次加载失败时会一直停在“正在启动剪存 ClipNest…”。需要错误状态和重试按钮。
- `App.tsx` 的 `handleCopyItem`、`handleCopyFingerprint`：没有检查 `res.ok`，复制失败也显示“已复制”。
- `App.tsx` 其余异步回调没有 `catch`，调用被拒绝时界面没有反应。建议统一封装。
- `components/SettingsView.tsx` 约 67 行：口令长度用 `.length`（UTF-16），后端按字符数计算，含 emoji 时两边判断不一致。改用 `Array.from(passphrase.trim()).length`。

### P3 前端样式与无障碍

- `index.css` 浅色主题：`--text-tertiary: #7c8aa0`、`--green: #16a34a`、`--amber: #d97706` 用作小号文字时，与白底的对比度只有 3.5、3.3、3.2，低于 4.5:1。加深颜色，或单独增加文字用的变量。深色主题的 `--text-tertiary: #728096` 在 `--surface` 上约为 3.98:1，同样不够。
- `.device-badge`（约 935 行）和 `.folded-run-toggle`（约 974 行）是 `inline-flex`，`text-overflow: ellipsis` 对里面的文字不生效，长设备名会被硬切。把文字包进 `span`，省略样式放到 `span` 上并加 `min-width: 0`。
- 没有处理 `prefers-reduced-motion`。
- 搜索框和手动输入密钥的输入框缺少 `aria-label`。
- `components/ClipList.tsx` 约 256–301 行：筛选按钮用了 `role="tablist"` / `role="tab"`，但没有对应的 `tabpanel`。改成普通按钮加 `aria-pressed`。
- `SettingsView.tsx` 里的行内样式建议移到 `index.css`。

## Harmony（`Apps/ClipNestHarmony`）

- P3：`tests/protocol-vectors.test.ts:89` 的 PBKDF2 60 万次迭代测试在本机用时 5004 ms，超过 bun 默认的 5000 ms 而失败（其余 29 项通过）。给这一项设置更长的超时，例如 30 秒；**不要减少迭代次数**，那是协议的一部分。

## Relay（`Relay`）

- P3：`src/index.ts` 约 951 行。下载 Blob 时按块流式读取，如果同一 Blob 在中途被替换，旧 generation 的分块消失，下载会以 “Missing blob chunk” 中断。触发概率低。可以延迟删除旧 generation，或确认各客户端遇到中断会重试。
- 其余部分没有发现需要修改的问题，现有 28 项测试全部通过。

## 建议各端核对的一致性

这些是 Apple 端本轮修过的问题，其他平台**没有检查**是否存在：

- 透明 PNG 转 JPEG 后背景变黑：编码前先铺白底。
- `#RGB` 三位色值被识别为颜色，但没有显示色块。
- 8 位色值按 `#RRGGBBAA` 解析。
- 复制图片时应写入图片本身，而不是 OCR 文字。
- 读取本地历史失败时保留当前列表，不要显示成空历史。

本轮没有改动线上协议、加密格式或中继接口，各平台不需要为此做兼容。

## 验证命令

```bash
(cd Packages/ClipNestCoreGo && go vet ./... && go test ./...)
(cd Apps/ClipNestDesktop && go vet ./... && go test ./...)
(cd Relay && npx vitest run)
(cd Apps/ClipNestHarmony && bun test)
```

桌面端前端、Android 的命令请以各自目录的配置为准。

## 没有审查的范围

- Android 和 Harmony：只核对了中继游标和孤儿清理两处。
- 官网、Rust 代码：没有看。
- Go 和桌面端的测试、Relay 类型检查、前端构建：本轮没有得到结果，修改前请先跑一遍作为基线。
