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
    "x86_64-apple-darwin"
    "aarch64-apple-ios"
    "aarch64-apple-ios-sim"
    "x86_64-apple-ios"
)

echo "==> Rust toolchain: $(rustc --version)"

pushd "$RUST_DIR" >/dev/null

export MACOSX_DEPLOYMENT_TARGET=15.0
export IPHONEOS_DEPLOYMENT_TARGET=18.0

for target in "${TARGETS[@]}"; do
    echo "==> Building clipnest-ffi (--release) for $target..."
    if [[ "$target" == aarch64-* ]]; then
        RUSTFLAGS="${RUSTFLAGS:-} -C target-feature=+aes,+sha2" \
            cargo build --release -p clipnest-ffi --target "$target"
    else
        cargo build --release -p clipnest-ffi --target "$target"
    fi
done

popd >/dev/null

STAGING_HEADERS="$(mktemp -d)"
MAC_FAT_DIR="$(mktemp -d)"
SIM_FAT_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGING_HEADERS" "$MAC_FAT_DIR" "$SIM_FAT_DIR"' EXIT
cp "$HEADERS_DIR/clipnest_core.h" "$STAGING_HEADERS/"
cp "$HEADERS_DIR/module.modulemap" "$STAGING_HEADERS/"

lipo -create \
    "$RUST_DIR/target/aarch64-apple-darwin/release/libclipnest_ffi.a" \
    "$RUST_DIR/target/x86_64-apple-darwin/release/libclipnest_ffi.a" \
    -output "$MAC_FAT_DIR/libclipnest_ffi.a"

lipo -create \
    "$RUST_DIR/target/aarch64-apple-ios-sim/release/libclipnest_ffi.a" \
    "$RUST_DIR/target/x86_64-apple-ios/release/libclipnest_ffi.a" \
    -output "$SIM_FAT_DIR/libclipnest_ffi.a"

mkdir -p "$OUT_DIR"
rm -rf "$XCFRAMEWORK"

echo "==> Packaging $XCFRAMEWORK..."
xcodebuild -create-xcframework \
    -library "$MAC_FAT_DIR/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -library "$RUST_DIR/target/aarch64-apple-ios/release/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -library "$SIM_FAT_DIR/libclipnest_ffi.a" \
    -headers "$STAGING_HEADERS" \
    -output "$XCFRAMEWORK"

echo "==> Built XCFramework:"
du -sh "$XCFRAMEWORK"
for target in "${TARGETS[@]}"; do
    ls -lh "$RUST_DIR/target/$target/release/libclipnest_ffi.a"
done
