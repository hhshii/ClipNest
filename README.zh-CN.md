<p align="center">
  <img src="Apps/SharedAssets/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="112" height="112" alt="剪存应用图标">
</p>

<h1 align="center">剪存</h1>

<p align="center">极速、端到端加密的跨设备剪贴板同步。</p>

<p align="center">
  <a href="README.md" lang="en">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://clipnest-app.pages.dev"><strong>访问官网</strong></a> · <a href="https://clipnest-app.pages.dev/support/">技术支持</a> · <a href="https://clipnest-app.pages.dev/privacy/">隐私政策</a><br>
  支持 macOS 15、iOS / iPadOS 18、Windows 10、Android 8 及 HarmonyOS NEXT 或更高版本
</p>

## 关于剪存

剪存（ClipNest）通过同一套端到端加密协议，在 Apple、Windows、Android 与鸿蒙设备之间同步文本、链接、颜色、图片和视频。在 iPhone 上可以留在当前 App，通过控制中心或操作按钮与 Mac 双向接力。

## iPhone 与 Mac 快捷接力

1. 在 Mac 菜单栏打开剪存，开启「复制自动同步」和「自动写入本机剪贴板」。两端打开局域网同步，按系统提示允许本地网络访问和 Mac 传入连接。
2. 在 iPhone 的「剪存 → 设置 → 快捷接力 → 连接 Mac」核对房间指纹。若指纹不同，点 Mac 剪存设置中的「显示配对码」，用 iPhone 扫码。
3. 下拉 iPhone 控制中心，点「＋ → 添加控制」，搜索「剪存」，添加「智能接力」。支持操作按钮的机型也可在「设置 → 操作按钮 → 控制」中选它。
4. 在「设置 → App → 剪存 → 从其他 App 粘贴」选择「允许」。如果还没看到这个选项，先在其他 App 复制一段普通文字，点一次「智能接力」。

日常在一端复制文字、链接或图片，**点一次「智能接力」**，再到另一端粘贴。两边都有新复制时，控制会标记冲突并保留两边内容。可另外添加「发到 Mac」和「从 Mac 取回」控制，明确指定方向。单独使用「从 Mac 取回」只需写入手机剪贴板。

也可以在「快捷接力」中添加系统快捷指令「剪存接力」，由系统提供输入，按提示授权。它支持轻点背面，遇到冲突时弹出方向选择。快捷指令取剪贴板的第一项，超过 9 MB 的图片会在本机临时归档并解包，以保留原图。局域网支持最高 25 MiB 的 PNG 和 JPEG。

**按 App 自动接力**。添加「剪存自动发送」和「剪存自动取回」，先运行一次完成授权、建立基准。在快捷指令中为指定 App 设置离开时发送、进入时取回。自动取回只处理最近两分钟内的更新，并保留本机尚未发送的复制。触发时读取的是系统剪贴板，内容可能来自其他 App。iOS 27 还支持在截屏存入剪贴板时运行「发到 Mac」。

局域网直连独立于 Apple 接力。跨网可使用已启用的云中继或 iCloud。同一房间的设备共享历史记录。

## 主要功能

- **三种同步通道**。同 Wi-Fi 下通过局域网直连（Bonjour / mDNS + TLS-PSK）点对点传输，跨网络由自托管 Cloudflare Workers 加密中继实时转发，Apple 设备还可选开启 iCloud 同步（端到端加密的 iCloud KVS 实时同步、CloudKit 归档与媒体同步，以及可配置的自动清理策略）。每个通道都可以独立开关。
- **全平台原生体验**。macOS 菜单栏常驻监听，支持原生开机自启（`SMAppService`）与全通道一键拉取（Pull-All）；iPhone 与 iPad 提供最新记录大卡（Hero Latest Card）、iPad 分栏侧边栏、大爆炸分词选词（Big Bang）、主屏幕小组件、控制中心控件、系统分享扩展、`PasteButton` 与 App Intents；同时提供 Windows、Android 和 HarmonyOS NEXT 原生客户端。
- **历史记录与媒体**。支持文本、链接、颜色、图片与视频的搜索、置顶收藏、自动分类和链接参数清理。
- **自托管中继**。Release 构建不内置默认中继地址。将 `Relay/` 中的 Cloudflare Workers + Durable Objects 中继部署到自己的账号后，在客户端填入 `wss://` 或 `https://` 地址即可使用；Apple 设备之间会通过 iCloud KVS 自动同步中继地址。

## 隐私

每条剪贴板记录和媒体文件在离开设备前都会在本地完成 AES-256-GCM 加密。Apple 设备通过 iCloud 钥匙串自动同步密钥，跨平台通过自定义口令或同步密钥配对，无需注册账号。macOS 与 Windows 端会自动跳过密码管理器和系统隐藏剪贴板内容。

## 本地开发

`ClipNestWidgets` 执行控制中心动作，`ClipNestActions` 执行快捷指令扩展动作。两个目标都需要与 iOS 主 App 共用 App Group、钥匙串访问组、iCloud 容器和键值存储。五个已签名模板位于 `Apps/ClipNestIOS/Shortcuts`。修改动作定义后，可在 macOS 上运行 `python3 scripts/build-handoff-shortcuts.py` 重新生成，签名时由 Apple 验证模板。

在 Xcode 中打开 `ClipNest.xcodeproj`，选择 `ClipNestMac` 或 `ClipNestIOS` 方案。首次真机调试时，请在 Signing & Capabilities 中配置 Apple Development Team、App Group、iCloud Keychain 与 CloudKit Container。如需在本地开发时配置默认中继地址，可复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`（供 Debug Xcode 构建使用）或复制 `.env.local.example` 为 `.env.local`（供中继与跨平台开发使用）。

在仓库根目录运行共享 Swift 核心包单元测试或带缓存的 Xcode 命令行构建：

```sh
swift test --package-path Packages/ClipNestCore
./scripts/xcode-cached-build.sh -project ClipNest.xcodeproj -scheme ClipNestMac build
```

- **其他平台客户端**：[Windows（`Apps/ClipNestDesktop`）](Apps/ClipNestDesktop/README.md)、[Android（`Apps/ClipNestAndroid`）](Apps/ClipNestAndroid/README.md) 与 [HarmonyOS NEXT（`Apps/ClipNestHarmony`）](Apps/ClipNestHarmony/README.md) 的构建与测试方式见各自目录的 README。
- **中继与官网**：Cloudflare Workers 中继位于 `Relay/`（支持 `pnpm test` 和 `pnpm typecheck`），官网项目位于 [`site/`](site/README.md)。
- **文档与基准**：架构设计、加密协议与本机回环性能测试见 [docs/architecture.md](docs/architecture.md)、[docs/protocol.md](docs/protocol.md) 与 [Benchmarks/README.md](Benchmarks/README.md)。

## 支持与反馈

如有问题或建议，可以在 [GitHub Issues](https://github.com/hhshii/ClipNest/issues) 提交反馈，或[通过邮件联系剪存](mailto:sngfw123@gmail.com)。
