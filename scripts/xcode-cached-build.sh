#!/usr/bin/env bash
set -euo pipefail

# Universal worktree-safe Xcode build wrapper:
# - Isolated DerivedData per worktree (zero build.db / SwiftPM lock contention)
# - Shared global LLVM CAS compilation cache across all worktrees
# - Shared SwiftPM cloned SourcePackages cache
# - Complete Swift & Clang Prefix Mapping (SDK, Toolchain, Project, Worktree Root, DerivedData,
#   and SourcePackages — including both logical & physical paths when symlinks like /tmp -> /private/tmp exist)
#   passed via command-line overrides so Xcode targets AND local/remote SwiftPM packages all reach ~100% CAS hit rate.
#
# Usage:
#   scripts/xcode-cached-build.sh [xcodebuild args...]
#
# Environment overrides:
#   XCODE_CACHE_ROOT       Base cache dir (default: ~/Library/Caches/XcodeWorktreeCache)
#   XCODE_CAS_PATH         Shared CAS dir (default: $XCODE_CACHE_ROOT/CAS)
#   XCODE_DERIVED_DATA     Override per-worktree DerivedData dir
#   XCODE_CACHE_REMARKS    Set to 1 to emit compiler cache HIT/MISS remarks (default: 0)
#   XCODE_EXTRA_XCCONFIG   Optional extra .xcconfig to include (e.g. local signing config)

WORKTREE_PHYSICAL="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
WORKTREE_PHYSICAL="$(cd "$WORKTREE_PHYSICAL" && pwd -P)"
# Also capture logical path (e.g. /tmp/... when physical is /private/tmp/...)
PWD_LOGICAL="$(pwd -L)"
WORKTREE_LOGICAL="$WORKTREE_PHYSICAL"
if [[ "$WORKTREE_PHYSICAL" == /private/* && "$PWD_LOGICAL" == "${WORKTREE_PHYSICAL#/private}"* ]]; then
  WORKTREE_LOGICAL="${WORKTREE_PHYSICAL#/private}"
fi
WORKTREE_HASH="$(printf '%s' "$WORKTREE_PHYSICAL" | shasum -a 256 | awk '{print substr($1,1,12)}')"
WORKTREE_NAME="$(basename "$WORKTREE_PHYSICAL")"

CACHE_ROOT_RAW="${XCODE_CACHE_ROOT:-$HOME/Library/Caches/XcodeWorktreeCache}"
mkdir -p "$CACHE_ROOT_RAW"
CACHE_ROOT_PHYSICAL="$(cd "$CACHE_ROOT_RAW" && pwd -P)"

CAS_PATH="${XCODE_CAS_PATH:-$CACHE_ROOT_PHYSICAL/CAS}"
SOURCE_PACKAGES_RAW="${XCODE_SOURCE_PACKAGES_PATH:-$CACHE_ROOT_RAW/SourcePackages}"
DERIVED_DATA_RAW="${XCODE_DERIVED_DATA:-$CACHE_ROOT_RAW/DerivedData/${WORKTREE_NAME}-${WORKTREE_HASH}}"
EMIT_REMARKS="${XCODE_CACHE_REMARKS:-0}"

mkdir -p "$CAS_PATH" "$SOURCE_PACKAGES_RAW" "$DERIVED_DATA_RAW"
CAS_PATH="$(cd "$CAS_PATH" && pwd -P)"
SOURCE_PACKAGES_PHYSICAL="$(cd "$SOURCE_PACKAGES_RAW" && pwd -P)"
DERIVED_DATA_PHYSICAL="$(cd "$DERIVED_DATA_RAW" && pwd -P)"

# Helper to add both physical and logical (symlinked) prefix mappings when they differ.
add_prefix_pair() {
  local physical="$1"
  local logical="$2"
  local virtual="$3"
  PREFIX_MAP_LIST+=("${physical}=${virtual}")
  if [[ "$logical" != "$physical" ]]; then
    PREFIX_MAP_LIST+=("${logical}=${virtual}")
  fi
}

PREFIX_MAP_LIST=()
add_prefix_pair "$WORKTREE_PHYSICAL" "$WORKTREE_LOGICAL" "/^worktree"
add_prefix_pair "$DERIVED_DATA_PHYSICAL" "$DERIVED_DATA_RAW" "/^dd"
add_prefix_pair "$SOURCE_PACKAGES_PHYSICAL" "$SOURCE_PACKAGES_RAW" "/^spm"
PREFIX_MAPS="${PREFIX_MAP_LIST[*]}"

CMD=(
  xcodebuild
  -derivedDataPath "$DERIVED_DATA_PHYSICAL"
  -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_PHYSICAL"
)

if [[ -n "${XCODE_EXTRA_XCCONFIG:-}" && -f "${XCODE_EXTRA_XCCONFIG}" ]]; then
  CMD+=(-xcconfig "${XCODE_EXTRA_XCCONFIG}")
fi

CMD+=(
  "COMPILATION_CACHE_ENABLE_CACHING=YES"
  "COMPILATION_CACHE_CAS_PATH=${CAS_PATH}"
  "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES"
  "CLANG_ENABLE_EXPLICIT_MODULES=YES"
  "SWIFT_ENABLE_EXPLICIT_MODULES=YES"
  "SWIFT_ENABLE_PREFIX_MAPPING=YES"
  "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES"
  "CLANG_ENABLE_PREFIX_MAPPING=YES"
  "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES"
  "SWIFT_OTHER_PREFIX_MAPPINGS=${PREFIX_MAPS}"
  "CLANG_OTHER_PREFIX_MAPPINGS=${PREFIX_MAPS}"
)

if [[ "$EMIT_REMARKS" == "1" ]]; then
  CMD+=("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES")
fi

echo "[xcode-cached-build] worktree : $WORKTREE_PHYSICAL"
echo "[xcode-cached-build] derived  : $DERIVED_DATA_PHYSICAL"
echo "[xcode-cached-build] cas      : $CAS_PATH"

exec "${CMD[@]}" "$@"
