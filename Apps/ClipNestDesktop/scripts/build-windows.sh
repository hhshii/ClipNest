#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${APP_DIR}/dist"

echo "==> Building embedded Web UI with Bun..."
(
  cd "${APP_DIR}/frontend"
  bun install --frozen-lockfile
  bun run build
)

mkdir -p "${DIST_DIR}"

echo "==> Cross-compiling Windows amd64 (pure Go, CGO_ENABLED=0, windowsgui)..."
(
  cd "${APP_DIR}"
  GOTOOLCHAIN=auto GOOS=windows GOARCH=amd64 CGO_ENABLED=0 \
    go build -ldflags="-s -w -H=windowsgui" -o "${DIST_DIR}/ClipNest-windows-amd64.exe" .
)

if [[ "${BUILD_ARM64:-0}" == "1" ]]; then
  echo "==> Cross-compiling Windows arm64 (pure Go, CGO_ENABLED=0, windowsgui)..."
  (
    cd "${APP_DIR}"
    GOTOOLCHAIN=auto GOOS=windows GOARCH=arm64 CGO_ENABLED=0 \
      go build -ldflags="-s -w -H=windowsgui" -o "${DIST_DIR}/ClipNest-windows-arm64.exe" .
  )
fi

ls -lh "${DIST_DIR}"/ClipNest-windows-*.exe
