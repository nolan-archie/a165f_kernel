#!/usr/bin/env bash
# scripts/build-susfs-dev.sh
#
# Everything for the `susfs-dev` branch in one file:
#   1. Sync the vendored SukiSU Nova builtin-new source to its reviewed pin
#   2. Run your existing build.sh (unchanged)
#   3. Read the REAL .config/Makefile it produced
#   4. Send a Telegram build card (pass or fail)
#   5. Write GITHUB_OUTPUT values so the workflow can create the Release
#
# Usage: ./scripts/build-susfs-dev.sh <repo-root>
# Requires env: BOT_TOKEN, CHAT_ID (Telegram). Optional: KERNEL_SRC_DIR, KSU_DIR, DOT_CONFIG_OVERRIDE

set -uo pipefail

REPO_ROOT="${1:?Usage: $0 <repo-root>}"
BRANCH="susfs-dev"

# ---- CONFIG -----------------------------------------------------------------
KERNEL_SRC_DIR="${KERNEL_SRC_DIR:-$REPO_ROOT/kernel-5.10}"
KSU_DIR="${KSU_DIR:-$KERNEL_SRC_DIR/drivers/kernelsu}"
SYNC_SCRIPT="$REPO_ROOT/sync-manager-detection.sh"
SYMBOL_CHECK_SCRIPT="$REPO_ROOT/scripts/verify-susfs-symbols.sh"
source "$REPO_ROOT/scripts/sukisu-upstream.env"
KSU_SOURCE_LABEL="SukiSU Nova ($SUKISU_BRANCH @ ${SUKISU_COMMIT:0:8})"
DEVICE="A165F"
GITHUB_REPO="${GITHUB_REPOSITORY:-nolan-archie/a165f_kernel}"
# Telegram creds come from BOT_TOKEN/CHAT_ID (set by kernel_builder.yml)
# and are read directly by scripts/lib-telegram.sh — sourced below.
# -----------------------------------------------------------------------------

# Symlink handling (same as before)
if [ ! -e "$KSU_DIR" ]; then
  echo "[update] KSU_DIR missing, resolving real source..."
  CANDIDATE=""
  [ -d "$KERNEL_SRC_DIR/KernelSU/kernel" ] && CANDIDATE="$KERNEL_SRC_DIR/KernelSU/kernel"
  [ -z "$CANDIDATE" ] && [ -d "$KERNEL_SRC_DIR/KernelSU" ] && CANDIDATE="$KERNEL_SRC_DIR/KernelSU"
  if [ -z "$CANDIDATE" ]; then
    CANDIDATE="$(find "$KERNEL_SRC_DIR" -maxdepth 3 -type d -iname "kernel" \
      \( -ipath "*sukisu*" -o -ipath "*kernelsu*" \) 2>/dev/null | head -n1)"
  fi
  if [ -n "$CANDIDATE" ]; then
    [ ! -f "$CANDIDATE/Makefile" ] && CANDIDATE="$(dirname "$(find "$CANDIDATE" -maxdepth 3 -type f -iname "Makefile" 2>/dev/null | head -n1)")"
    ln -sfn "$(realpath --relative-to="$KERNEL_SRC_DIR/drivers" "$CANDIDATE")" "$KERNEL_SRC_DIR/drivers/kernelsu"
    echo "[update] Symlinked drivers/kernelsu -> $CANDIDATE"
  fi
fi

# Shared Telegram helpers (send_telegram_html / send_build_card)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-telegram.sh"

BUILD_LOG="$REPO_ROOT/build.log"
: > "$BUILD_LOG" || {
  echo "[ERROR] Cannot create build log at $BUILD_LOG" >&2
  exit 1
}

log_build() {
  printf '%s\n' "$*" | tee -a "$BUILD_LOG"
}

run_logged() {
  "$@" 2>&1 | tee -a "$BUILD_LOG"
  local -a pipeline_status=("${PIPESTATUS[@]}")
  local command_status="${pipeline_status[0]}"
  local tee_status="${pipeline_status[1]:-0}"
  if [ "$command_status" -ne 0 ]; then
    return "$command_status"
  fi
  return "$tee_status"
}

# ============================ Step 1: sync manager files =======================
if [ ! -f "$SYNC_SCRIPT" ]; then
  log_build "[ERROR] sync-manager-detection.sh not found at $SYNC_SCRIPT"
  exit 1
fi
if [ ! -f "$SYMBOL_CHECK_SCRIPT" ]; then
  log_build "[ERROR] SUSFS precompile check not found at $SYMBOL_CHECK_SCRIPT"
  exit 1
fi
if [ ! -d "$KSU_DIR" ]; then
  log_build "[ERROR] KSU_DIR '$KSU_DIR' does not exist."
  exit 1
fi

log_build "[update] Syncing SukiSU Nova builtin-new at $SUKISU_COMMIT..."
SYNC_EXIT=0
run_logged bash "$SYNC_SCRIPT" "$KSU_DIR" || SYNC_EXIT=$?
if [ "$SYNC_EXIT" -ne 0 ]; then
  log_build "[update] SukiSU source sync failed (exit $SYNC_EXIT); build will be skipped."
fi
# Verify the current upstream SukiSU API after syncing its UAPI and event
# handlers. Unsupported API changes stop the weekly build before publishing.
COMPAT_EXIT="$SYNC_EXIT"
if [ "$SYNC_EXIT" -eq 0 ]; then
  run_logged bash "$REPO_ROOT/scripts/apply-sukisu-manager-uapi.sh" "$REPO_ROOT" || COMPAT_EXIT=$?
fi
if [ "$COMPAT_EXIT" -eq 0 ]; then
  log_build "[verify] Checking SukiSU SUSFS symbols and Linux 5.10 pathname ABIs..."
  run_logged bash "$SYMBOL_CHECK_SCRIPT" "$KERNEL_SRC_DIR" "$KSU_DIR" || COMPAT_EXIT=$?
fi

# ============================ Step 2: build ====================================
cd "$REPO_ROOT"
RUN_TAG="$(date -u '+%Y%m%d')-${BRANCH}-$(git rev-parse --short HEAD)"
export BUILD_KERNEL_VERSION="$RUN_TAG"
export PACKAGE_PREFIX="SukiSU-Nova"
export KSU_BUILD_REF="$SUKISU_BRANCH"
export KSU_BUILD_COMMIT="$SUKISU_COMMIT"
export KSU_BUILD_VERSION="$SUKISU_KSU_VERSION"
log_build "[build] BUILD_KERNEL_VERSION=$BUILD_KERNEL_VERSION"
log_build "[build] SukiSU driver $KSU_BUILD_VERSION / Manager v$SUKISU_MANAGER_VERSION / UAPI 7"

BUILD_STARTED=0
if [ "$COMPAT_EXIT" -eq 0 ]; then
  BUILD_STARTED=1
  export BUILD_LOG_APPEND=1
  set +e
  ./build.sh
  BUILD_EXIT=$?
  set -e
else
  log_build "[build] Skipping compile because SukiSU Manager compatibility could not be applied."
  BUILD_EXIT="$COMPAT_EXIT"
fi

if [ "$BUILD_EXIT" -eq 0 ] && ! grep -Fq -- "-- SukiSU version: ${SUKISU_KSU_VERSION} [" "$BUILD_LOG"; then
  log_build "[verify] Expected SukiSU driver version ${SUKISU_KSU_VERSION}; build did not report it."
  BUILD_EXIT=1
fi

DIST_ZIP="$REPO_ROOT/dist/${PACKAGE_PREFIX}-A165F-${RUN_TAG}-packaged.zip"
if [ "$BUILD_EXIT" -eq 0 ] && [ ! -s "$DIST_ZIP" ]; then
  log_build "[verify] Build returned success but the expected package is missing or empty: $DIST_ZIP"
  BUILD_EXIT=1
fi
if [ "$BUILD_EXIT" -ne 0 ]; then
  DIST_ZIP=""
fi

# ============================ Step 3: verify =================================
DOT_CONFIG=""
if [ "$BUILD_STARTED" -eq 1 ] && [ "$BUILD_EXIT" -eq 0 ]; then
  DOT_CONFIG="${DOT_CONFIG_OVERRIDE:-}"
fi
if [ "$BUILD_STARTED" -eq 1 ] && [ "$BUILD_EXIT" -eq 0 ] && [ -z "$DOT_CONFIG" ]; then
  for candidate in \
    "$REPO_ROOT/out/target/product/a16/obj/KERNEL_OBJ/.config" \
    "$REPO_ROOT/out/target/product/a16/obj/KERNEL_OBJ/kernel-5.10/.config"
  do
    [ -f "$candidate" ] && { DOT_CONFIG="$candidate"; break; }
  done
  [ -z "$DOT_CONFIG" ] && DOT_CONFIG="$(find "$REPO_ROOT/out" -maxdepth 6 -name ".config" 2>/dev/null | head -n1 || true)"
fi
if [ "$BUILD_EXIT" -eq 0 ] && { [ -z "$DOT_CONFIG" ] || [ ! -s "$DOT_CONFIG" ]; }; then
  log_build "[verify] Build returned success but no usable .config was found."
  BUILD_EXIT=1
  DIST_ZIP=""
  DOT_CONFIG=""
fi
log_build "[verify] Using .config: ${DOT_CONFIG:-none found}"

# KSU version
KSU_VERSION_DISPLAY="$SUKISU_BRANCH @ ${SUKISU_COMMIT:0:12}"

# Surface the kernel UAPI in build metadata so a manager/kernel mismatch is
# visible when checking a released artifact.
KSU_UAPI_VERSION="unknown"
UAPI_HEADER="$KSU_DIR/include/uapi/supercall.h"
if [ -f "$UAPI_HEADER" ]; then
  KSU_UAPI_VERSION="$(sed -nE 's/^[[:space:]]*#define[[:space:]]+KERNEL_SU_UAPI_VERSION[[:space:]]+([0-9]+).*/\1/p' "$UAPI_HEADER" | head -n1)"
  [ -n "$KSU_UAPI_VERSION" ] || KSU_UAPI_VERSION="unknown"
fi
log_build "[verify] KernelSU UAPI: ${KSU_UAPI_VERSION}"

# EXPECTED_HASH / EXPECTED_SIZE — robust parsing
MANAGER_EXPECTED_HASH="unknown"
MANAGER_EXPECTED_SIZE="unknown"
if [ -f "$KSU_DIR/Makefile" ]; then
  # Try multiple patterns: :=, =, ?=, +=
  HASH_MATCH="$(grep -hoE 'KSU_EXPECTED_HASH[[:space:]]*[:+]?=[[:space:]]*[a-fA-F0-9]+' "$KSU_DIR/Makefile" 2>/dev/null | head -n1 || true)"
  SIZE_MATCH="$(grep -hoE 'KSU_EXPECTED_SIZE[[:space:]]*[:+]?=[[:space:]]*(0x)?[0-9a-fA-F]+' "$KSU_DIR/Makefile" 2>/dev/null | head -n1 || true)"
  [ -n "$HASH_MATCH" ] && MANAGER_EXPECTED_HASH="$(echo "$HASH_MATCH" | sed -E 's/.*[=:][[:space:]]*//')"
  [ -n "$SIZE_MATCH" ] && MANAGER_EXPECTED_SIZE="$(echo "$SIZE_MATCH" | sed -E 's/.*[=:][[:space:]]*//')"
fi

# Also check in manager/ subdir if not found in Makefile
if [ "$MANAGER_EXPECTED_HASH" = "unknown" ]; then
  HASH_MATCH="$(grep -rhoE 'EXPECTED_HASH[[:space:]]*[=:][[:space:]]*"?[a-fA-F0-9]+"?' "$KSU_DIR" 2>/dev/null | head -n1 || true)"
  [ -n "$HASH_MATCH" ] && MANAGER_EXPECTED_HASH="$(echo "$HASH_MATCH" | sed -E 's/.*[=:][[:space:]]*//; s/"//g')"
fi
if [ "$MANAGER_EXPECTED_SIZE" = "unknown" ]; then
  SIZE_MATCH="$(grep -rhoE 'EXPECTED_SIZE[[:space:]]*[=:][[:space:]]*(0x)?[0-9a-fA-F]+' "$KSU_DIR" 2>/dev/null | head -n1 || true)"
  [ -n "$SIZE_MATCH" ] && MANAGER_EXPECTED_SIZE="$(echo "$SIZE_MATCH" | sed -E 's/.*[=:][[:space:]]*//')"
fi

# SuSFS version — handle #define and string variations
SUSFS_VERSION="unknown"
SUSFS_MATCH="$(grep -rhoE 'SUSFS_VERSION[[:space:]]+"[^"]+"' "$KSU_DIR" 2>/dev/null | head -n1 || true)"
[ -z "$SUSFS_MATCH" ] && SUSFS_MATCH="$(grep -rhoE 'SUSFS_VERSION[[:space:]]+[vV][0-9.]+' "$KSU_DIR" 2>/dev/null | head -n1 || true)"
[ -n "$SUSFS_MATCH" ] && SUSFS_VERSION="$(echo "$SUSFS_MATCH" | sed -E 's/.*"([^"]+)".*/\1/; s/.*[[:space:]]+([vV][0-9.]+).*/\1/')"

# Hook type
HOOK_TYPE="unknown"
if [ -f "$DOT_CONFIG" ]; then
  if grep -q '^CONFIG_KSU_SUSFS_INLINE_HOOK=y' "$DOT_CONFIG"; then HOOK_TYPE="SUSFS inline hooks"
  elif grep -q '^CONFIG_KSU_LSM_SECURITY_HOOKS=y' "$DOT_CONFIG"; then HOOK_TYPE="LSM security hooks"
  elif grep -q '^CONFIG_KPROBES=y' "$DOT_CONFIG"; then HOOK_TYPE="Kprobes"
  elif grep -q '^CONFIG_MODULES=y' "$DOT_CONFIG"; then HOOK_TYPE="LKM"
  fi
fi

# Features — compact, only show enabled
declare -A FEATURE_CHECKS=(
  ["SuSFS"]="CONFIG_KSU_SUSFS"
  ["SUSFS inline hooks"]="CONFIG_KSU_SUSFS_INLINE_HOOK"
  ["Priority UID filter"]="CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER"
  ["KPM"]="CONFIG_KPM"
  ["Magic Mount"]="CONFIG_KSU_SUSFS_SUS_MOUNT"
  ["LZ4K"]="CONFIG_LZ4K"
  ["LZ4KD"]="CONFIG_LZ4KD"
  ["BBR"]="CONFIG_TCP_CONG_BBR"
  ["CAKE"]="CONFIG_NET_SCH_CAKE"
  ["WireGuard"]="CONFIG_WIREGUARD"
  ["NTSYNC"]="CONFIG_NTSYNC"
  ["DroidSpaces"]="CONFIG_TMPFS_POSIX_ACL"
)
FEATURES_BLOCK=""
if [ -f "$DOT_CONFIG" ]; then
  for label in "${!FEATURE_CHECKS[@]}"; do
    symbol="${FEATURE_CHECKS[$label]}"
    if grep -q "^${symbol}=y" "$DOT_CONFIG"; then
      FEATURES_BLOCK="${FEATURES_BLOCK}${label} = true
"
    fi
  done
  [ -z "$FEATURES_BLOCK" ] && FEATURES_BLOCK="(none enabled)"
else
  FEATURES_BLOCK="(.config not found)"
fi

# Kernel version
KERNEL_FULL_VERSION="unknown"
IMAGE_PATH="$REPO_ROOT/out/target/product/a16/obj/KERNEL_OBJ/kernel-5.10/arch/arm64/boot/Image.gz"
if [ "$BUILD_EXIT" -eq 0 ] && [ -s "$IMAGE_PATH" ]; then
  KERNEL_FULL_VERSION="$(zcat "$IMAGE_PATH" 2>/dev/null | strings | grep 'Linux version' | sed -n '1p')"
  [ -n "$KERNEL_FULL_VERSION" ] || KERNEL_FULL_VERSION="unknown"
fi

# Write clean info file for GitHub Release
INFO_FILE="$REPO_ROOT/build-info.env"
if [ "$BUILD_EXIT" -eq 0 ]; then
{
  echo "## Build Info"
  echo ""
  echo "| Field | Value |"
  echo "|-------|-------|"
  echo "| **Device** | $DEVICE |"
  echo "| **Branch** | $BRANCH |"

  kver_short="${KERNEL_FULL_VERSION:-unknown}"
  [ "$kver_short" != "unknown" ] && kver_short="$(echo "$kver_short" | sed 's/Linux version //; s/ (.*//')"
  echo "| **Kernel** | $kver_short |"

  [ "${KSU_VERSION_DISPLAY:-unknown}" != "unknown" ] && echo "| **KSU Version** | $KSU_VERSION_DISPLAY |"
  echo "| **KSU Driver Version** | $SUKISU_KSU_VERSION |"
  echo "| **Manager Version** | $SUKISU_MANAGER_VERSION ($SUKISU_KSU_VERSION-7) |"
  [ "$KSU_UAPI_VERSION" != "unknown" ] && echo "| **Kernel UAPI** | $KSU_UAPI_VERSION |"
  [ "$HOOK_TYPE" != "unknown" ] && echo "| **Hook** | $HOOK_TYPE |"
  [ "$SUSFS_VERSION" != "unknown" ] && echo "| **SuSFS** | $SUSFS_VERSION |"
  [ "$MANAGER_EXPECTED_HASH" != "unknown" ] && echo "| **Manager Hash** | \`${MANAGER_EXPECTED_HASH:0:16}...\` |"
  [ "$MANAGER_EXPECTED_SIZE" != "unknown" ] && echo "| **Manager Size** | $MANAGER_EXPECTED_SIZE |"

  echo ""
  echo "### Enabled Features"
  echo ""
  if [ "$FEATURES_BLOCK" != "(.config not found)" ] && [ "$FEATURES_BLOCK" != "(none enabled)" ]; then
    echo "$(echo "$FEATURES_BLOCK" | grep '= true' | sed 's/ = true//' | sed 's/^/- /')"
  else
    echo "$FEATURES_BLOCK"
  fi
  echo ""
  echo "---"
  echo "Built: $(date -u '+%Y-%m-%d %H:%M UTC')"
} > "$INFO_FILE"
fi

# ============================ Step 4: notify + outputs =========================
if [ "$BUILD_EXIT" -eq 0 ] && [ -n "$DIST_ZIP" ]; then
  log_build "[build] SUCCESS — $DIST_ZIP"
  echo "status=success" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "artifact_path=$DIST_ZIP" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "run_tag=$RUN_TAG" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  RELEASE_NAME="$(date -u '+%b %d, %Y')"
  echo "release_name=${BRANCH} build — ${RELEASE_NAME} ($(git rev-parse --short HEAD))" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "info_file=$INFO_FILE" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "kernel_short=$(_tg_short_kver 2>/dev/null || echo "${KERNEL_FULL_VERSION:-unknown}" | sed 's/Linux version //; s/ (.*//')" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "ksu_version=${KSU_VERSION_DISPLAY:-unknown}" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "ksu_driver_version=$SUKISU_KSU_VERSION" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "susfs_version=${SUSFS_VERSION:-unknown}" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  {
    echo "features_block<<TG_FEATURES_EOF"
    echo "$FEATURES_BLOCK" | grep '= true' | sed 's/ = true//'
    echo "TG_FEATURES_EOF"
  } >> "${GITHUB_OUTPUT:-/dev/stdout}"
  # Success ping is now sent by the workflow's "final Telegram ping" step,
  # once the real release download link exists — no premature/linkless card here.
else
  log_build "[build] FAILED (exit $BUILD_EXIT, artifact: ${DIST_ZIP:-none})"
  echo "status=failure" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  LOG_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPO}/actions/runs/${GITHUB_RUN_ID:-}"
  send_build_card "failure" ""
  exit 1
fi
