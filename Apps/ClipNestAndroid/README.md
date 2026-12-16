# ClipNest Android (剪存)

Native Android client for **ClipNest (剪存)** built with **Kotlin + Jetpack Compose + Material 3**, 100% wire-compatible with macOS, iOS, Windows, and HarmonyOS ClipNest clients.

## Features

- **100% Swift-Compatible End-to-End Encryption**:
  - PBKDF2-HMAC-SHA256 (`600,000` iterations, salt `clipnest.passphrase.pbkdf2.salt.v2`)
  - HKDF-SHA256 domain-separated keys (`encKey`, `blobKey`, `roomAuthToken`, `lanRoomTag`, `lanPSK`)
  - Self-verifying 48-char hex `roomID` (`SHA256(roomAuthToken)[0..24]`) and 8-char uppercase `roomFingerprint`
  - AES-256-GCM combined wire format (`12B IV || ciphertext || 16B tag`) matching Apple CryptoKit `AES.GCM.SealedBox.combined`
  - Domain-separated encrypted media blobs (`PUT/GET /blob/:room/:blobID`) with AAD `clipnest.blob:<roomID>:<blobID>` for payloads > 384 KiB
  - Android Keystore (`AndroidKeyStore`) AES-256-GCM hardware-backed key wrapping for the 256-bit master key
- **Independent Sync Channels**:
  - Instant-toggle **LAN** (`NsdManager` `_clipnest._tcp` discovery & advertisement with `r=<lanRoomTag>` TXT record) and **Relay** (`OkHttp` WebSocket `/ws` with `X-ClipNest-Room-Auth`, `{"type":"ping"}` keepalive, exponential backoff reconnect, plus `POST /publish`, `GET /recent`, `PUT/GET /blob/:room/:blobID`)
  - Configurable Relay URL with inline validation (`wss://`/`https://`, loopback-only `ws://`/`http://`) and Reset Default (`wss://clipnest-relay.fawen.workers.dev`)
- **Android-Native Workflows**:
  - **Foreground Sync Service** (`ClipNestSyncService`) with low-priority persistent notification and quick capture/pull actions
  - **Quick Settings Tile** (`ClipNestTileService`) for 1-tap clipboard capture & sync directly from the notification shade
  - **Share Sheet Receiver** (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`) for text, URLs, images, and videos
  - **Foreground auto-capture** toggle, manual **"读取并同步剪贴板"** CTA button, and **PickVisualMedia** picker

## Build & Test

```bash
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
export ANDROID_HOME="$HOME/Library/Android/sdk"

cd Apps/ClipNestAndroid

# Run JVM unit tests (including byte-for-byte Swift test vector verification)
./gradlew testDebugUnitTest

# Build debug APK
./gradlew assembleDebug

# Install & launch on a connected device/emulator
"$ANDROID_HOME/platform-tools/adb" install -r app/build/outputs/apk/debug/app-debug.apk
"$ANDROID_HOME/platform-tools/adb" shell am start -n app.fawen.clipnest/.MainActivity
```
