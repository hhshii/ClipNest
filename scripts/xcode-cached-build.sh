#!/usr/bin/env bash
set -euo pipefail

# Delegates to the global ~/.local/bin/xcodebuild-cached wrapper when installed.
if command -v xcodebuild-cached >/dev/null 2>&1; then
  exec xcodebuild-cached "$@"
fi

echo "xcodebuild-cached not found in PATH; falling back to /usr/bin/xcodebuild" >&2
exec /usr/bin/xcodebuild "$@"
