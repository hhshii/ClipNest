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

剪存（ClipNest）在复制的瞬间就将内容推送到其他设备，而不是等到粘贴时才临时拉取。通过同一套端到端加密协议，在 Apple、Windows、Android 与鸿蒙设备之间同步文本、链接、颜色、图片和视频。

## 主要功能

- **三种同步通道**。同 Wi-Fi 下通过局域网直连（Bonjour / mDNS + TLS-PSK）点对点传输，跨网络由 Cloudflare Workers 加密中继实时转发，Apple 设备还可选开启 iCloud 同步。每个通道都可以独立开关。
- **全平台原生体验**。macOS 菜单栏常驻监听；iPhone 与 iPad 提供主屏幕小组件、系统分享扩展、`PasteButton` 与 App Intents；同时提供 Windows、Android 和 HarmonyOS NEXT 原生客户端。
- **历史记录与媒体**。支持文本、链接、颜色、图片与视频的搜索、置顶收藏、自动分类和链接参数清理。
- **支持自托管中继**。你可以将 `Relay/` 中的 Cloudflare Workers + Durable Objects 中继部署到自己的账号，通过 `wss://` 或 `https://` 接入，也可以直接使用默认中继。

## 隐私

每条剪贴板记录和媒体文件在离开设备前都会在本地完成 AES-256-GCM 加密。Apple 设备通过 iCloud 钥匙串自动同步密钥，跨平台通过自定义口令或同步密钥配对，无需注册账号。macOS 与 Windows 端会自动跳过密码管理器和系统隐藏剪贴板内容。

## 本地开发

在 Xcode 中打开 `ClipNest.xcodeproj`，选择 `ClipNestMac` 或 `ClipNestIOS` 方案。首次真机调试时，请在 Signing & Capabilities 中配置 Apple Development Team、App Group、iCloud Keychain 与 CloudKit Container。

在仓库根目录运行共享 Swift 核心包的单元测试：

```sh
swift test --package-path Packages/ClipNestCore
```

- **其他平台客户端**：[Windows（`Apps/ClipNestDesktop`）](Apps/ClipNestDesktop/README.md)、[Android（`Apps/ClipNestAndroid`）](Apps/ClipNestAndroid/README.md) 与 [HarmonyOS NEXT（`Apps/ClipNestHarmony`）](Apps/ClipNestHarmony/README.md) 的构建与测试方式见各自目录的 README。
- **中继与官网**：Cloudflare Workers 中继位于 `Relay/`（支持 `pnpm test` 和 `pnpm typecheck`），官网项目位于 [`site/`](site/README.md)。
- **文档与基准**：架构设计、加密协议与本机回环性能测试见 [docs/architecture.md](docs/architecture.md)、[docs/protocol.md](docs/protocol.md) 与 [Benchmarks/README.md](Benchmarks/README.md)。

## 支持与反馈

如有问题或建议，可以在 [GitHub Issues](https://github.com/hhshii/ClipNest/issues) 提交反馈，或[通过邮件联系剪存](mailto:sngfw123@gmail.com)。
