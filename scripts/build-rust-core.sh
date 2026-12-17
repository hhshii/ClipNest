#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$ROOT_DIR/Packages/ClipNestCoreRust"
HEADERS_DIR="$RUST_DIR/crates/clipnest-ffi/include"
OUT_DIR="$ROOT_DIR/Packages/ClipNestCore/Binaries"
XCFRAMEWORK="$OUT_DIR/ClipNestCoreFFI.xcframework"

TARGETS=(
    "aarch64-apple-darwin"
    "aarch64-apple-ios"
    "aarch64-apple-ios-sim"
)

echo "==> Rust toolchain: $(rustc --version)"

pushd "$RUST_DIR" >/dev/null

# Enable ARMv8 hardware crypto extensions (AES, PMULL/NEON, SHA2) baseline on all Apple Silicon / iOS arm64 devices.
export RUSTFLAGS="${RUSTFLAGS:-} -C target-feature=+aes,+sha2"

for target in "${TARGETS[@]}"; do
    echo "==> Building clipnest-ffi (--release) for $target..."
    cargo build --release -p clipnest-ffi --target "$target"
done

popd >/dev/null

STAGING_HEADERS="$(mktemp -d)"
trap 'rm -rf "$STAGING_HEADERS"' EXIT
cp "$HEADERS_DIR/clipnest_core.h" "$STAGING_HEADERS/"
cp "$HEADERS_DIR/module.modulemap" "$STAGING_HEADERS/"

mkdir -p "$OUT_DIR"
rm -rf "$XCFRAMEWORK"

echo "==> Packaging $XCFRAMEWORK..."
xcodebuild -create-xcframework \
    -library "$RUST_DIR/target/aarch64-apple-darwin/release/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -library "$RUST_DIR/target/aarch64-apple-ios/release/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -library "$RUST_DIR/target/aarch64-apple-ios-sim/release/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -output "$XCFRAMEWORK"

echo "==> Built XCFramework:"
du -sh "$XCFRAMEWORK"
for target in "${TARGETS[@]}"; do
    ls -lh "$RUST_DIR/target/$target/release/libclipnest_ffi.a"
done
