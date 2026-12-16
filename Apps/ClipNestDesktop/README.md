# ClipNest Desktop (剪存桌面端)

Cross-platform desktop client for **ClipNest (剪存)** built with pure-Go **[MyGo](https://github.com/egoist/mygo)** (`CGO_ENABLED=0`) targeting **Windows (`amd64` / `arm64`)** via WebView2 + Win32 native clipboard APIs, and runnable on **macOS** (`WKWebView`) for local preview.

## Features
- **System Tray + Compact Popover Window** (`400×560`, light & dark mode aware, hide-to-tray on close, single-instance lock, tray menu with Show/Hide, Pause/Resume monitoring, Quit).
- **Instant Channel Toggle Pills (`LAN` & `Relay`)** in the header with live 3-state indicators (green = connected, amber = connecting/waiting, gray = off), persisted immediately.
- **Zero-Knowledge E2EE Compatible with ClipNest macOS / iOS / Android / HarmonyOS NEXT**:
  - PBKDF2-HMAC-SHA256 (600,000 iterations, salt `clipnest.passphrase.pbkdf2.salt.v2`)
  - HKDF-SHA256 derived `encKey`, `blobKey`, `roomAuthToken`, `lanRoomTag`, `lanPSK`, `roomID`, and 8-char `roomFingerprint`
  - AES-256-GCM combined format (`12B nonce || ciphertext || 16B tag`) and AAD `clipnest.blob:<roomID>:<blobID>`
  - Master key protected at rest with **Windows DPAPI** (`CryptProtectData` / `CryptUnprotectData`) on Windows (`0600` file on non-Windows).
- **Native Pure-Go Windows Clipboard Engine (`internal/clipboard/clipboard_windows.go`)**:
  - `AddClipboardFormatListener` on a hidden `HWND_MESSAGE` window (`user32.dll` / `kernel32.dll` / `shell32.dll`, zero cgo)
  - Supports `CF_UNICODETEXT`, `PNG`, `CF_DIB` / `CF_DIBV5` (full pure-Go DIB decoder & encoder), and `CF_HDROP` file/image/video drops
  - Respects `ExcludeClipboardContentFromMonitorProcessing` & `CanIncludeInClipboardHistory` (concealed sync key export + password manager exclusion)
- **Relay Server URL Configuration**: Configurable self-hosted Relay URL (or optional local `CLIPNEST_DEFAULT_RELAY_URL` env override) with inline `wss://` / `https://` (+ loopback) validation.

## Prerequisites
- Go `1.27.3+` (or Go `1.26+` with `GOTOOLCHAIN=auto`)
- [Bun](https://bun.sh) `1.4+` for building the embedded React + TypeScript + Vite frontend

## Build & Test Commands

```bash
cd Apps/ClipNestDesktop

# 1. Build embedded web UI
cd frontend && bun install --frozen-lockfile && bun run build && cd ..

# 2. Run all Go unit & loopback E2EE relay tests (including Swift vector verification)
GOTOOLCHAIN=auto CGO_ENABLED=0 go test -v ./...

# 3. Cross-compile Windows amd64 (and optionally arm64) GUI binary from macOS/Linux
./scripts/build-windows.sh
# or with arm64 included:
BUILD_ARM64=1 ./scripts/build-windows.sh

# 4. Build macOS arm64 binary for local dev preview
make build-darwin
```
