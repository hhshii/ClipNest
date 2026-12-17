#!/usr/bin/env bash
set -euo pipefail

# Build ClipNest Rust shared core (clipnest-ffi) for Android ABIs (arm64-v8a, armeabi-v7a)
# and place libclipnest_ffi.so into Apps/ClipNestAndroid/app/src/main/jniLibs/.

export PATH="$HOME/.cargo/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUST_DIR="${REPO_ROOT}/Packages/ClipNestCoreRust"
JNILIBS_DIR="${REPO_ROOT}/Apps/ClipNestAndroid/app/src/main/jniLibs"
MIN_SDK="${ANDROID_MIN_SDK:-26}"

if [[ ! -d "${RUST_DIR}" ]]; then
  echo "error: Rust workspace not found at ${RUST_DIR}" >&2
  exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo not found in PATH (expected under \$HOME/.cargo/bin)" >&2
  exit 1
fi

if ! cargo ndk --version >/dev/null 2>&1; then
  echo "error: cargo-ndk is not installed. Install with:" >&2
  echo "  cargo install cargo-ndk" >&2
  exit 1
fi

if command -v rustup >/dev/null 2>&1; then
  INSTALLED_TARGETS="$(rustup target list --installed)"
  for target in aarch64-linux-android armv7-linux-androideabi; do
    if ! grep -qx "${target}" <<< "${INSTALLED_TARGETS}"; then
      echo "Installing missing Rust target: ${target}"
      rustup target add "${target}"
    fi
  done
fi

mkdir -p "${JNILIBS_DIR}"

echo "Building clipnest-ffi for Android (arm64-v8a, armeabi-v7a, minSdk=${MIN_SDK})..."
(
  cd "${RUST_DIR}"
  cargo ndk \
    --platform "${MIN_SDK}" \
    -t arm64-v8a \
    -t armeabi-v7a \
    -o "${JNILIBS_DIR}" \
    build --release -p clipnest-ffi
)

echo "Built Android JNI libraries:"
ls -lh "${JNILIBS_DIR}/arm64-v8a/libclipnest_ffi.so" "${JNILIBS_DIR}/armeabi-v7a/libclipnest_ffi.so"
