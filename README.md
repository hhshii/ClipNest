<p align="center">
  <img src="Apps/SharedAssets/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="112" height="112" alt="ClipNest app icon">
</p>

<h1 align="center">ClipNest</h1>

<p align="center">Fast, end-to-end encrypted clipboard sync across your devices.</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

<p align="center">
  <a href="https://clipnest-app.pages.dev"><strong>Visit Website</strong></a> · <a href="https://clipnest-app.pages.dev/support/">Support</a> · <a href="https://clipnest-app.pages.dev/privacy/">Privacy Policy</a><br>
  macOS 15+, iOS/iPadOS 18+, Windows 10+, Android 8+, and HarmonyOS NEXT
</p>

## About

ClipNest syncs text, links, colors, images, and videos across Apple, Windows, Android, and HarmonyOS devices with one end-to-end encrypted protocol. Use Control Center or the Action button to transfer a copy between iPhone and Mac while staying in your current app.

## Quick handoff between iPhone and Mac

1. Keep ClipNest running in the Mac menu bar. Enable automatic capture, automatic pasteboard writes, and LAN sync. Allow local network access on both devices and incoming connections on the Mac.
2. Open **设置 → 快捷接力 → 连接 Mac** in ClipNest on iPhone. If the room fingerprints differ, choose **显示配对码** in Mac settings and scan it with the iPhone.
3. In Control Center, tap **+ → Add a Control**, search for ClipNest and add **智能接力**. On supported iPhones, you can also assign it under **Settings → Action Button → Controls**.
4. In **Settings → Apps → ClipNest → Paste from Other Apps**, select **Allow**. If the option is missing, copy some sample text in another app and tap **智能接力** once.

Copy text, a link or an image on either device, **tap 智能接力 once**, then paste on the other device. When both sides have new copies, the control signals a conflict and leaves both clipboards intact. Add **发到 Mac** and **从 Mac 取回** for explicit transfers. The receive-only control can run with paste access set to Ask.

To let Shortcuts supply clipboard access, install **剪存接力** from the setup screen and follow the permission prompts. It supports Back Tap and presents a direction picker on conflict. These shortcuts use the first clipboard item. For images over 9 MB, Shortcuts creates and extracts a temporary local archive to pass the original as a file. LAN transfers support PNG and JPEG images up to 25 MiB.

For app-specific triggers, add **剪存自动发送** and **剪存自动取回** and run them once to establish a baseline. In Shortcuts, set a personal automation to send changes when you leave an app or fetch updates when you open one. Automatic retrieval accepts copies up to two minutes old and preserves unsent local changes. The system clipboard at trigger time can contain data from another app. iOS 27 also supports triggering **发到 Mac** when a screenshot is saved to the clipboard.

LAN sync works independently of Apple Handoff. The optional Relay and iCloud channels serve paired devices across networks. Devices in the same room share clipboard history.

## Features

- **Three sync channels.** Direct peer-to-peer sync over local Wi-Fi (Bonjour/mDNS + TLS-PSK), a self-hosted Cloudflare Workers relay for cross-network sync, and optional Apple iCloud sync (E2EE iCloud KVS realtime sync, CloudKit archive and media, plus configurable auto-cleanup). Each channel can be toggled independently.
- **Native apps everywhere.** macOS menu bar watcher with native launch-at-login (`SMAppService`) and Pull-All; iPhone and iPad app with a Hero Latest Card, iPad split-view sidebar, Big Bang text splitting, Home Screen widgets, Control Center controls, Share Extension, `PasteButton`, and App Intents; plus native clients for Windows, Android, and HarmonyOS NEXT.
- **History and media.** Keep searchable clipboard history and pinned items for plain text, URLs, colors, images, and videos, with automatic content tagging and link cleanup.
- **Self-hosted relay.** Release builds ship with no embedded default relay URL. Deploy the Cloudflare Workers and Durable Objects relay in `Relay/` to your own account and configure your `wss://` or `https://` endpoint; on Apple devices, the Relay URL syncs automatically across devices via iCloud KVS.

## Privacy

Every clipboard item and media file is encrypted on-device with AES-256-GCM before leaving your device. Keys sync through iCloud Keychain on Apple devices or via a passphrase or sync key across platforms, with no account required. On macOS and Windows, concealed and password-manager clipboard items are skipped automatically.

## Development

**ClipNestWidgets** runs Control Center actions, and **ClipNestActions** runs the Shortcuts extension. Both targets need the iOS app’s App Group, Keychain access group, iCloud container, and key-value store. The five signed templates are bundled in `Apps/ClipNestIOS/Shortcuts`. To regenerate them after changing the action definition, run `python3 scripts/build-handoff-shortcuts.py` on macOS. Apple validates each workflow during signing.

Open `ClipNest.xcodeproj` in Xcode and select the `ClipNestMac` or `ClipNestIOS` scheme. For first-time device builds, configure your Apple Development Team, App Group, iCloud Keychain, and CloudKit container under Signing & Capabilities. For local development with a default Relay URL, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` (Debug Xcode builds) or `.env.local.example` to `.env.local` (Relay / cross-platform dev).

Run the shared Swift core tests or cached CLI Xcode builds from the repository root:

```sh
swift test --package-path Packages/ClipNestCore
./scripts/xcode-cached-build.sh -project ClipNest.xcodeproj -scheme ClipNestMac build
```

- **Other clients:** Build and test instructions live in [Windows (`Apps/ClipNestDesktop`)](Apps/ClipNestDesktop/README.md), [Android (`Apps/ClipNestAndroid`)](Apps/ClipNestAndroid/README.md), and [HarmonyOS NEXT (`Apps/ClipNestHarmony`)](Apps/ClipNestHarmony/README.md).
- **Relay and website:** The Cloudflare Workers relay is in `Relay/` (`pnpm test` and `pnpm typecheck`), and the website is in [`site/`](site/README.md).
- **Specs and benchmarks:** See [docs/architecture.md](docs/architecture.md), [docs/protocol.md](docs/protocol.md), and [Benchmarks/README.md](Benchmarks/README.md).

## Support

For questions or feedback, open an issue on [GitHub](https://github.com/hhshii/ClipNest/issues) or [email ClipNest support](mailto:sngfw123@gmail.com).
