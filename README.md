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

ClipNest pushes clipboard items as soon as you copy them instead of waiting until you paste. Sync text, links, colors, images, and videos across Apple, Windows, Android, and HarmonyOS devices with one shared end-to-end encrypted protocol.

## Features

- **Three sync channels.** Direct peer-to-peer sync over local Wi-Fi (Bonjour/mDNS + TLS-PSK), a self-hosted Cloudflare Workers relay for cross-network sync, and optional Apple iCloud sync (E2EE iCloud KVS realtime sync, CloudKit archive and media, plus configurable auto-cleanup). Each channel can be toggled independently.
- **Native apps everywhere.** macOS menu bar watcher with native launch-at-login (`SMAppService`) and Pull-All; iPhone and iPad app with a Hero Latest Card, iPad split-view sidebar, Big Bang text splitting, Home Screen widgets, Control Center controls, Share Extension, `PasteButton`, and App Intents; plus native clients for Windows, Android, and HarmonyOS NEXT.
- **History and media.** Keep searchable clipboard history and pinned items for plain text, URLs, colors, images, and videos, with automatic content tagging and link cleanup.
- **Self-hosted relay.** Release builds ship with no embedded default relay URL. Deploy the Cloudflare Workers and Durable Objects relay in `Relay/` to your own account and configure your `wss://` or `https://` endpoint; on Apple devices, the Relay URL syncs automatically across devices via iCloud KVS.

## Privacy

Every clipboard item and media file is encrypted on-device with AES-256-GCM before leaving your device. Keys sync through iCloud Keychain on Apple devices or via a passphrase or sync key across platforms, with no account required. On macOS and Windows, concealed and password-manager clipboard items are skipped automatically.

## Development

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
