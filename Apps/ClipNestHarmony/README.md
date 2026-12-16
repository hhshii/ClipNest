# ClipNest for HarmonyOS NEXT (剪存鸿蒙版)

Native **HarmonyOS NEXT (API 12+ / HarmonyOS 5.0+)** Stage-Model ArkTS + ArkUI client for **ClipNest (剪存)**, 100% wire- and crypto-compatible with the macOS, iOS, Windows, and Android clients.

## Architecture

```text
Apps/ClipNestHarmony/
├── AppScope/                          # Bundle metadata (app.fawen.clipnest, v0.1.0, code 4)
├── build-profile.json5                # DevEco Studio 5.0+ / API 12 build configuration
├── hvigorfile.ts & hvigor/            # Hvigor Stage-Model build scripts
├── oh-package.json5                   # OHPM package manifest
├── entry/
│   └── src/main/
│       ├── module.json5               # Permissions + EntryAbility + Share receiver skills
│       └── ets/
│           ├── core/                  # Pure ArkTS/TS E2EE, wire models, framing, store & coordinator
│           │   ├── CryptoEngine.ts    # Pluggable crypto backend interface
│           │   ├── WebCryptoEngine.ts # WebCrypto backend for `bun test`
│           │   ├── E2EECrypto.ts      # PBKDF2-SHA256 (600k), HKDF-SHA256, AES-256-GCM, blob AAD
│           │   ├── ClipItem.ts        # Models, SHA-256 contentHash, canonical JSON, secret filter
│           │   ├── SyncEnvelope.ts    # Wire envelope v1 + canonical JSON
│           │   ├── LANFrameCodec.ts   # 4-byte big-endian length-prefixed TCP framing
│           │   ├── RelayEndpoint.ts   # Endpoint validation, WS/HTTP URLs, backoff, frame parser
│           │   ├── ContentClassifier.ts # URL/color/OTP/email classifier & tracking param cleaner
│           │   ├── ClipStore.ts       # History dedup, pinning, expiry, search, JSON snapshot
│           │   ├── SyncSettings.ts    # HarmonyOS sync preferences
│           │   └── SyncCoordinator.ts # Dual-channel LAN + Relay + encrypted >384KiB blob routing
│           ├── platform/              # HarmonyOS NEXT Native Kits
│           │   ├── HarmonyCryptoEngine.ets  # @kit.CryptoArchitectureKit (cryptoFramework)
│           │   ├── AssetKeyProvider.ets     # @kit.AssetStoreKit + @kit.ArkData fallback
│           │   ├── PreferencesStore.ets     # @kit.ArkData + @kit.CoreFileKit media storage
│           │   ├── HarmonyRelayTransport.ets # @kit.NetworkKit (webSocket + http)
│           │   ├── HarmonyLANTransport.ets   # @kit.NetworkKit (mdns _clipnest._tcp + socket)
│           │   ├── ClipboardBridge.ets      # @kit.BasicServicesKit (pasteboard) + @kit.ImageKit
│           │   ├── MediaPickerBridge.ets    # @kit.MediaLibraryKit (PhotoViewPicker) + fileIo
│           │   └── ShareIntentParser.ets    # Want share receiver (text/URL/image/video)
│           ├── entryability/
│           │   └── EntryAbility.ets         # UIAbility lifecycle & onNewWant share handler
│           ├── viewmodel/
│           │   └── ClipNestViewModel.ets    # Reactive state, instant channel toggles, pairing
│           ├── components/
│           │   ├── ChannelPill.ets          # 3-state LAN/Relay pill (connected/waiting/off)
│           │   ├── ClipItemCard.ets         # Text/URL/Color/Image/Video/File card
│           │   └── SettingsSheet.ets        # Toggles, Relay URL, Passphrase, PasteButton import
│           └── pages/
│               └── Index.ets                # Main ArkUI page + floating PasteButton dock
└── tests/                             # Bun unit & Swift test-vector interoperability suite
```

## HarmonyOS NEXT Native Highlights

- **Zero-Permission-Friction Clipboard Read (`PasteButton`)**: Uses HarmonyOS NEXT's official Security Component (`PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })`) in both the floating bottom action bar and the Settings sync-key importer, avoiding the restricted `ohos.permission.READ_PASTEBOARD` entitlement.
- **Hardware-Backed E2EE Key Storage**: Uses `@kit.AssetStoreKit` (`asset`) with `DEVICE_FIRST_UNLOCKED` accessibility to persist the 256-bit master key, falling back cleanly to `@kit.ArkData` Preferences in Previewer environments.
- **Independent Instant Channel Toggles**: Tap **LAN** or **Relay** pills in the header (or switches in Settings) to toggle each transport immediately. Pills show 3 clear states: **Connected (green)**, **Waiting (amber)**, and **Off (gray)**. *(Note: iCloud / CloudKit is Apple-only; LAN uses mDNS `_clipnest._tcp` discovery with TXT `r=<lanRoomTag>` and enforces TLS 1.2 PSK via pluggable `LANTLSPSKAdapter`, never falling back to plaintext TCP — traffic seamlessly routes over E2EE Relay whenever no TLS-PSK adapter is loaded.)*
- **Encrypted Large Media Blobs**: Images and videos larger than **384 KiB** are automatically encrypted with AES-256-GCM using the domain-separated `blobKey` and AAD `clipnest.blob:<roomID>:<blobID>` before uploading via `PUT /blob/:room/:blobID`.

## Protocol Verification (`bun test`)

Verify 100% byte-for-byte compatibility against ClipNest's Swift-verified E2EE & wire test vectors (`docs/test-vectors.json`) on macOS/Linux/Windows using [Bun](https://bun.sh):

```bash
cd Apps/ClipNestHarmony
bun test
```

## Building & Signing in DevEco Studio

> **Prerequisites**: Huawei **DevEco Studio 5.0+** with **HarmonyOS 5.0.0 (API 12)** SDK installed, plus a HarmonyOS NEXT phone/tablet or DevEco Local Emulator.

1. **Open Project**:
   - Launch DevEco Studio → **File → Open** → select `Apps/ClipNestHarmony/`.
   - Wait for `ohpm` / Hvigor sync to complete.
2. **Configure Signing (Required for Real Device / Emulator)**:
   - Open **File → Project Structure → Project → Signing Configs**.
   - Check **Automatically generate signature** (sign in with your Huawei Developer account when prompted) to populate `signingConfigs` in `build-profile.json5` with your debug `.p12`, `.cer`, and `.p7b` profile for bundle `app.fawen.clipnest`.
3. **Run / Build HAP**:
   - Select your connected HarmonyOS NEXT device (USB debugging enabled) or API 12 emulator in the top toolbar and click **Run (`entry`)**.
   - Or build from the DevEco terminal:
     ```bash
     hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
     ```
   - The signed `.hap` output is located at `entry/build/default/outputs/default/entry-default-signed.hap`.
4. **Install via `hdc` (optional)**:
   ```bash
   hdc install entry/build/default/outputs/default/entry-default-signed.hap
   ```
