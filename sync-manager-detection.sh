#!/usr/bin/env bash
# Sync the vendored SukiSU Nova kernel source to the reviewed builtin-new pin.
# The Codeberg mirror is used when the announced primary cannot provide it.
# This script never commits or pushes changes.

set -euo pipefail

TARGET_DIR="${1:?Usage: $0 <path-to-drivers/kernelsu> }"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ROOT_DIR/scripts/sukisu-upstream.env"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

TRACKER_PATCH="$ROOT_DIR/scripts/builtin-new-kernel-5.10-compat.patch"
VERSION_PATCH="$ROOT_DIR/scripts/builtin-new-build-version.patch"
SUSFS_PATCH="$ROOT_DIR/scripts/builtin-new-susfs-v2.3-compat.patch"
PATH_ABI_APPLIER="$ROOT_DIR/scripts/apply-sukisu-susfs-5.10-path-abi.py"

if [[ ! -f "$TARGET_DIR/Makefile" ]]; then
  echo "[ERROR] $TARGET_DIR/Makefile not found; expected the kernelsu source directory." >&2
  exit 1
fi
TARGET_DIR="$(realpath "$TARGET_DIR")"
KSU_ROOT="$(dirname "$TARGET_DIR")"

tree_hash() {
  (
    cd "$TARGET_DIR"
    find . -type f -print0 | sort -z | xargs -0 -r sha256sum
  ) | sha256sum | awk '{print $1}'
}

clone_pinned_source() {
  local url="$1"
  git clone --quiet --filter=blob:none --no-checkout --single-branch \
    --branch "$SUKISU_BRANCH" "$url" "$WORK_DIR/upstream" || return 1

  if ! git -C "$WORK_DIR/upstream" cat-file -e "$SUKISU_COMMIT^{commit}" 2>/dev/null; then
    git -C "$WORK_DIR/upstream" fetch --quiet --no-tags origin "$SUKISU_COMMIT" || return 1
  fi
  git -C "$WORK_DIR/upstream" checkout --quiet --detach "$SUKISU_COMMIT" || return 1
  SOURCE_URL="$url"
}

SOURCE_URL=""
SOURCE_DESCRIPTION=""
REMOTE_SOURCE_FOUND=0
declare -A SEEN_SOURCE_URLS=()
for source_url in "$SUKISU_PRIMARY_URL" "$SUKISU_DOCUMENTED_PRIMARY_URL" "$SUKISU_MIRROR_URL"; do
  [[ -z "$source_url" || -n "${SEEN_SOURCE_URLS[$source_url]:-}" ]] && continue
  SEEN_SOURCE_URLS[$source_url]=1
  rm -rf "$WORK_DIR/upstream"
  echo "[sync] Trying $source_url for $SUKISU_COMMIT..."
  if clone_pinned_source "$source_url"; then
    REMOTE_SOURCE_FOUND=1
    SOURCE_DESCRIPTION="$source_url"
    break
  fi
  echo "[sync] $source_url did not provide the pinned commit."
done

if [[ "$REMOTE_SOURCE_FOUND" -eq 0 ]]; then
  # Keep weekly builds independent of upstream hosting availability. The
  # checked-in snapshot is tied to the same immutable commit and already has
  # the reviewed Linux 5.10/SUSFS compatibility adaptations applied.
  VENDORED_ROOT="$ROOT_DIR/kernel-5.10/KernelSU"
  VENDORED_KERNEL="$VENDORED_ROOT/kernel"
  SNAPSHOT_META="$VENDORED_ROOT/UPSTREAM"
  if ! grep -Fxq "Commit: $SUKISU_COMMIT" "$SNAPSHOT_META" 2>/dev/null || \
     [[ ! -f "$VENDORED_ROOT/LICENSE" || ! -f "$VENDORED_ROOT/.gitignore" ]]; then
    echo "[ERROR] No remote supplied $SUKISU_COMMIT and the checked-in SukiSU snapshot is missing or pinned to another commit." >&2
    exit 1
  fi

  for required in Kconfig Makefile ksu.c include/uapi/supercall.h \
                  manager/throne_tracker.c manager/pkg_observer.c \
                  feature/sucompat.c supercall/supercall.c selinux/sepolicy.c \
                  selinux/rules.c downstream/slow_avc_audit_defs.h \
                  feature/selinux_hide.c feature/selinux_hide_arm64.c; do
    if [[ ! -f "$VENDORED_KERNEL/$required" ]]; then
      echo "[ERROR] Pinned SukiSU snapshot is missing kernel/$required." >&2
      exit 1
    fi
  done

  # This is an already-adapted snapshot, not a fresh upstream checkout. Check
  # its compatibility sentinels before allowing it to stand in for the remote.
  if grep -Fq 'guarded_mutex_lock(&throne_tracker_mutex)' "$VENDORED_KERNEL/manager/throne_tracker.c" || \
     ! grep -Fq 'KSU_BUILD_COMMIT' "$VENDORED_KERNEL/Makefile" || \
     ! grep -Fq 'REPO_BRANCH := builtin-new' "$VENDORED_KERNEL/Makefile" || \
     ! grep -Fq 'defined(CMD_SUSFS_SET_PRIORITY_UID_FILTER)' "$VENDORED_KERNEL/manager/pkg_observer.c" || \
     ! grep -Fq 'defined(CMD_SUSFS_SET_SUS_PATH_UID_FILTER)' "$VENDORED_KERNEL/manager/pkg_observer.c" || \
     ! grep -Fq '#ifdef CMD_SUSFS_SET_SUS_PATH_UID_FILTER' "$VENDORED_KERNEL/supercall/supercall.c" || \
     ! grep -Fq '#ifdef CMD_SUSFS_SET_PRIORITY_UID_FILTER' "$VENDORED_KERNEL/supercall/supercall.c" || \
     ! grep -Fq 'CONFIG_KSU_SUSFS_V24_SELINUX_TABLES' "$VENDORED_KERNEL/selinux/sepolicy.c" || \
     ! grep -Fq 'struct selinux_policy *backup_sepolicy;' "$VENDORED_KERNEL/selinux/rules.c" || \
     ! grep -Fq 'extern bool ksu_selinux_hide_enabled __read_mostly;' "$VENDORED_KERNEL/downstream/slow_avc_audit_defs.h" || \
     ! grep -Fq 'bool ksu_selinux_hide_enabled __read_mostly = true;' "$VENDORED_KERNEL/feature/selinux_hide.c" || \
     ! grep -Fq 'bool ksu_selinux_hide_enabled __read_mostly;' "$VENDORED_KERNEL/feature/selinux_hide_arm64.c" || \
     ! grep -Fq 'The 5.10 SUSFS call sites run before user_path_at()' "$VENDORED_KERNEL/feature/sucompat.c"; then
    echo "[ERROR] No remote supplied $SUKISU_COMMIT and the checked-in snapshot lacks its reviewed compatibility adaptations." >&2
    exit 1
  fi

  rm -rf "$WORK_DIR/upstream"
  mkdir -p "$WORK_DIR/upstream"
  cp -a "$VENDORED_KERNEL" "$WORK_DIR/upstream/kernel"
  cp "$VENDORED_ROOT/LICENSE" "$WORK_DIR/upstream/LICENSE"
  cp "$VENDORED_ROOT/.gitignore" "$WORK_DIR/upstream/.gitignore"
  SOURCE_URL=""
  SOURCE_DESCRIPTION="checked-in compatibility-patched snapshot"
  echo "[sync] All remotes were unavailable; using the checked-in $SUKISU_COMMIT snapshot."
fi

UPSTREAM_DIR="$WORK_DIR/upstream/kernel"
for required in Kconfig Makefile ksu.c include/uapi/supercall.h manager/throne_tracker.c; do
  if [[ ! -f "$UPSTREAM_DIR/$required" ]]; then
    echo "[ERROR] Pinned SukiSU source is missing kernel/$required." >&2
    exit 1
  fi
done

# SukiSU's builtin-new tracker uses guarded_mutex_lock(), unavailable in this
# device's Linux 5.10 tree. Keep the reviewed compatibility patch when needed.
TRACKER="$UPSTREAM_DIR/manager/throne_tracker.c"
if grep -Fq 'guarded_mutex_lock(&throne_tracker_mutex)' "$TRACKER"; then
  git -C "$WORK_DIR/upstream" apply --check "$TRACKER_PATCH" || {
    echo "[ERROR] Linux 5.10 tracker compatibility patch no longer applies." >&2
    exit 1
  }
  git -C "$WORK_DIR/upstream" apply "$TRACKER_PATCH"
fi

# Use the reviewed pin in the kernel version string even when the vendored
# checkout is built from a detached source snapshot with no nested .git.
if ! grep -Fq 'KSU_BUILD_COMMIT' "$UPSTREAM_DIR/Makefile" || \
   ! grep -Fq 'REPO_BRANCH := builtin-new' "$UPSTREAM_DIR/Makefile"; then
  git -C "$WORK_DIR/upstream" apply --check "$VERSION_PATCH" || {
    echo "[ERROR] Pinned build-version patch no longer applies." >&2
    exit 1
  }
  git -C "$WORK_DIR/upstream" apply "$VERSION_PATCH"
fi

# The local SUSFS v2.3.0 tree predates builtin-new's optional UID-filter
# commands and v2.4 native SELinux tables. Guard those unavailable APIs and
# retain the legacy backup-policy query path for the local SELinux integration.
if ! grep -Fq 'defined(CMD_SUSFS_SET_PRIORITY_UID_FILTER)' "$UPSTREAM_DIR/manager/pkg_observer.c" || \
   ! grep -Fq 'defined(CMD_SUSFS_SET_SUS_PATH_UID_FILTER)' "$UPSTREAM_DIR/manager/pkg_observer.c" || \
   ! grep -Fq '#ifdef CMD_SUSFS_SET_SUS_PATH_UID_FILTER' "$UPSTREAM_DIR/supercall/supercall.c" || \
   ! grep -Fq '#ifdef CMD_SUSFS_SET_PRIORITY_UID_FILTER' "$UPSTREAM_DIR/supercall/supercall.c" || \
   ! grep -Fq 'CONFIG_KSU_SUSFS_V24_SELINUX_TABLES' "$UPSTREAM_DIR/selinux/sepolicy.c" || \
   ! grep -Fq 'struct selinux_policy *backup_sepolicy;' "$UPSTREAM_DIR/selinux/rules.c" || \
   ! grep -Fq 'extern bool ksu_selinux_hide_enabled __read_mostly;' "$UPSTREAM_DIR/downstream/slow_avc_audit_defs.h" || \
   ! grep -Fq 'bool ksu_selinux_hide_enabled __read_mostly = true;' "$UPSTREAM_DIR/feature/selinux_hide.c" || \
   ! grep -Fq 'bool ksu_selinux_hide_enabled __read_mostly;' "$UPSTREAM_DIR/feature/selinux_hide_arm64.c"; then
  git -C "$WORK_DIR/upstream" apply --check "$SUSFS_PATCH" || {
    echo "[ERROR] SUSFS v2.3.0 compatibility patch no longer applies." >&2
    exit 1
  }
  git -C "$WORK_DIR/upstream" apply "$SUSFS_PATCH"
fi

# Linux 5.10's fs/open.c and fs/stat.c SUSFS hooks pass const char __user **
# before user_path_at(). builtin-new's struct filename ** handlers are for a
# different call-site ABI and can fault when those pathname syscalls run.
if ! grep -Fq 'The 5.10 SUSFS call sites run before user_path_at()' \
     "$UPSTREAM_DIR/feature/sucompat.c"; then
  python3 "$PATH_ABI_APPLIER" "$UPSTREAM_DIR/feature/sucompat.c" || {
    echo "[ERROR] Linux 5.10 SUSFS pathname ABI adaptation failed; review upstream." >&2
    exit 1
  }
fi

BEFORE_HASH="$(tree_hash)"
rsync -a --delete \
  --exclude='/.clang-format' \
  --exclude='/.clangd' \
  --exclude='/.gitignore' \
  "$UPSTREAM_DIR/" "$TARGET_DIR/"
cp "$WORK_DIR/upstream/LICENSE" "$KSU_ROOT/LICENSE"
cp "$WORK_DIR/upstream/.gitignore" "$KSU_ROOT/.gitignore"
AFTER_HASH="$(tree_hash)"

# This checkout carried a nested clone of the old fork. Keep its local origin
# aligned with the source used for this vendored tree, without changing files.
if [[ -n "$SOURCE_URL" && -d "$KSU_ROOT/.git" ]] && git -C "$KSU_ROOT" remote get-url origin >/dev/null 2>&1; then
  git -C "$KSU_ROOT" remote set-url origin "$SOURCE_URL"
fi

if [[ "$BEFORE_HASH" == "$AFTER_HASH" ]]; then
  CHANGED=0
  echo "[sync] SukiSU Nova $SUKISU_BRANCH is already at $SUKISU_COMMIT with local compatibility patches ($SOURCE_DESCRIPTION)."
else
  CHANGED=1
  echo "[sync] Synced SukiSU Nova $SUKISU_BRANCH at $SUKISU_COMMIT from $SOURCE_DESCRIPTION."
fi

echo "CHANGED=$CHANGED" >> "${GITHUB_OUTPUT:-/dev/stdout}"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KSU_BUILD_REF=$SUKISU_BRANCH" >> "$GITHUB_ENV"
  echo "KSU_BUILD_COMMIT=$SUKISU_COMMIT" >> "$GITHUB_ENV"
fi
