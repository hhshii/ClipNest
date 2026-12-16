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

- **Three sync channels.** Direct peer-to-peer sync over local Wi-Fi (Bonjour/mDNS with TLS-PSK), a Cloudflare Workers relay for cross-network sync, and optional iCloud sync on Apple devices. Each channel can be toggled independently.
- **Native apps everywhere.** Menu bar watcher on macOS; iPhone and iPad app with Home Screen widgets, Share Extension, `PasteButton`, and App Intents; plus native clients for Windows, Android, and HarmonyOS NEXT.
- **History and media.** Keep searchable clipboard history and pinned items for plain text, URLs, colors, images, and videos, with automatic content tagging and link cleanup.
- **Self-hostable relay.** Run the Cloudflare Workers and Durable Objects relay in `Relay/` on your own account using `wss://` or `https://`, or connect to the default relay.

## Privacy

Every clipboard item and media file is encrypted on-device with AES-256-GCM before leaving your device. Keys sync through iCloud Keychain on Apple devices or via a passphrase or sync key across platforms, with no account required. On macOS and Windows, concealed and password-manager clipboard items are skipped automatically.

## Development

Open `ClipNest.xcodeproj` in Xcode and select the `ClipNestMac` or `ClipNestIOS` scheme. For first-time device builds, configure your Apple Development Team, App Group, iCloud Keychain, and CloudKit container under Signing & Capabilities.

Run the shared Swift core tests from the repository root:

```sh
swift test --package-path Packages/ClipNestCore
```

- **Other clients:** Build and test instructions live in [Windows (`Apps/ClipNestDesktop`)](Apps/ClipNestDesktop/README.md), [Android (`Apps/ClipNestAndroid`)](Apps/ClipNestAndroid/README.md), and [HarmonyOS NEXT (`Apps/ClipNestHarmony`)](Apps/ClipNestHarmony/README.md).
- **Relay and website:** The Cloudflare Workers relay is in `Relay/` (`pnpm test` and `pnpm typecheck`), and the website is in [`site/`](site/README.md).
- **Specs and benchmarks:** See [docs/architecture.md](docs/architecture.md), [docs/protocol.md](docs/protocol.md), and [Benchmarks/README.md](Benchmarks/README.md).

## Support

For questions or feedback, open an issue on [GitHub](https://github.com/hhshii/ClipNest/issues) or [email ClipNest support](mailto:sngfw123@gmail.com).
