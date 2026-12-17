#!/usr/bin/env bash
set -euo pipefail

# Build ClipNest Rust shared core (clipnest-ffi) for HarmonyOS NEXT (aarch64-unknown-linux-ohos)
# and copy libclipnest_ffi.so into Apps/ClipNestHarmony/entry/libs/arm64-v8a/.

export PATH="$HOME/.cargo/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUST_DIR="${REPO_ROOT}/Packages/ClipNestCoreRust"
OHOS_TARGET="aarch64-unknown-linux-ohos"
OUT_DIR="${REPO_ROOT}/Apps/ClipNestHarmony/entry/libs/arm64-v8a"

if [[ ! -d "${RUST_DIR}" ]]; then
  echo "error: Rust workspace not found at ${RUST_DIR}" >&2
  exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo not found in PATH (expected under \$HOME/.cargo/bin)" >&2
  exit 1
fi

# Resolve OpenHarmony NDK root from OHOS_NDK_HOME or DEVECO_SDK_HOME.
NDK_HOME="${OHOS_NDK_HOME:-}"
if [[ -z "${NDK_HOME}" && -n "${DEVECO_SDK_HOME:-}" ]]; then
  NDK_HOME="${DEVECO_SDK_HOME}/default/openharmony/native"
fi

if [[ -z "${NDK_HOME}" || ! -d "${NDK_HOME}" ]]; then
  echo "error: OpenHarmony NDK not found. Set OHOS_NDK_HOME (or DEVECO_SDK_HOME)." >&2
  echo "  Example: export OHOS_NDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native" >&2
  exit 1
fi

CLANG_BIN="${NDK_HOME}/llvm/bin/clang"
AR_BIN="${NDK_HOME}/llvm/bin/llvm-ar"
SYSROOT="${NDK_HOME}/sysroot"

if [[ ! -x "${CLANG_BIN}" ]]; then
  echo "error: OpenHarmony clang not found at ${CLANG_BIN}" >&2
  exit 1
fi

if command -v rustup >/dev/null 2>&1; then
  if ! rustup target list --installed | grep -qx "${OHOS_TARGET}"; then
    echo "Installing missing Rust target: ${OHOS_TARGET}"
    rustup target add "${OHOS_TARGET}"
  fi
fi

mkdir -p "${OUT_DIR}"

# Prefer ohrs (ohos-rs CLI) when installed; otherwise invoke cargo directly with OHOS NDK clang.
if command -v ohrs >/dev/null 2>&1; then
  echo "Building clipnest-ffi for ${OHOS_TARGET} via ohrs..."
  (
    cd "${RUST_DIR}/crates/clipnest-ffi"
    OHOS_NDK_HOME="${NDK_HOME}" ohrs build --arch arm64 --release --dist "${OUT_DIR}"
  )
else
  echo "Building clipnest-ffi for ${OHOS_TARGET} via cargo + OHOS NDK clang..."
  LINKER_WRAPPER="$(mktemp "${TMPDIR:-/tmp}/ohos-clang-XXXXXX.sh")"
  trap 'rm -f "${LINKER_WRAPPER}"' EXIT
  cat > "${LINKER_WRAPPER}" <<EOF
#!/usr/bin/env bash
exec "${CLANG_BIN}" --target=aarch64-linux-ohos --sysroot="${SYSROOT}" "\$@"
EOF
  chmod +x "${LINKER_WRAPPER}"

  (
    cd "${RUST_DIR}"
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="${LINKER_WRAPPER}" \
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_AR="${AR_BIN}" \
    CC_aarch64_unknown_linux_ohos="${CLANG_BIN}" \
    CFLAGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=${SYSROOT}" \
      cargo build --release --target "${OHOS_TARGET}" -p clipnest-ffi
  )

  cp "${RUST_DIR}/target/${OHOS_TARGET}/release/libclipnest_ffi.so" "${OUT_DIR}/libclipnest_ffi.so"
fi

echo "Built HarmonyOS NEXT shared library:"
ls -lh "${OUT_DIR}/libclipnest_ffi.so"
