#!/usr/bin/env bash
set -Eeuo pipefail

KSU_REPO="nolan-archie/KernelSU-Next2"
SYNC_WORKFLOW="weekly-sync.yml"
MANAGER_WORKFLOW="build-manager-ci.yml"
DOWNLOAD_DIR="${RUNNER_TEMP:-/tmp}/ksunext-manager"

if [[ -z "${GH_TOKEN:-}" ]]; then
  echo "Neither CROSS_REPO_TOKEN nor PAT_TOKEN is configured for KernelSU-Next2." >&2
  exit 1
fi
if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
  echo "Telegram bot token or chat ID is not configured." >&2
  exit 1
fi

latest_run_id() {
  local workflow="$1"
  local event="$2"
  local baseline="$3"

  gh run list \
    --repo "$KSU_REPO" \
    --workflow "$workflow" \
    --event "$event" \
    --limit 20 \
    --json databaseId \
    --jq "map(select(.databaseId > ${baseline})) | sort_by(.databaseId) | last | .databaseId // empty"
}

wait_for_run() {
  local workflow="$1"
  local event="$2"
  local baseline="$3"
  local timeout="$4"
  local deadline=$((SECONDS + timeout))
  local run_id status conclusion

  while (( SECONDS < deadline )); do
    run_id="$(latest_run_id "$workflow" "$event" "$baseline")"
    if [[ -n "$run_id" ]]; then
      IFS=$'\t' read -r status conclusion < <(
        gh run view "$run_id" --repo "$KSU_REPO" --json status,conclusion --jq '[.status, .conclusion] | @tsv'
      )
      if [[ "$status" == "completed" ]]; then
        if [[ "$conclusion" != "success" ]]; then
          echo "KernelSU-Next2 $workflow run $run_id ended with $conclusion." >&2
          gh run view "$run_id" --repo "$KSU_REPO" --json url --jq .url >&2
          return 1
        fi
        printf '%s\n' "$run_id"
        return 0
      fi
      echo "Waiting for KernelSU-Next2 $workflow run $run_id ($status)."
    fi
    sleep 15
  done

  echo "Timed out waiting for KernelSU-Next2 $workflow." >&2
  return 1
}

sync_baseline="$(gh run list \
  --repo "$KSU_REPO" \
  --workflow "$SYNC_WORKFLOW" \
  --limit 20 \
  --json databaseId \
  --jq 'map(.databaseId) | max // 0')"
echo "Starting KernelSU-Next2 sync with Pershoot's dev branch."
gh workflow run "$SYNC_WORKFLOW" --repo "$KSU_REPO" --ref dev >/dev/null
sync_run_id="$(wait_for_run "$SYNC_WORKFLOW" workflow_dispatch "$sync_baseline" 3600)"
echo "Pershoot sync completed in run $sync_run_id."

manager_artifacts="$(gh api \
  "repos/${KSU_REPO}/actions/runs/${sync_run_id}/artifacts?per_page=100" \
  --jq '[.artifacts[] | select(.name == "manager" and .expired == false)] | length')"

if (( manager_artifacts > 0 )); then
  manager_run_id="$sync_run_id"
  source_ref="$(gh api "repos/${KSU_REPO}/git/ref/heads/dev" --jq .object.sha)"
  echo "Using the Manager APK built by the successful upstream sync run."
else
  manager_baseline="$(gh run list \
    --repo "$KSU_REPO" \
    --workflow "$MANAGER_WORKFLOW" \
    --event repository_dispatch \
    --limit 20 \
    --json databaseId \
    --jq 'map(.databaseId) | max // 0')"
  echo "Upstream sync had no Manager artifact; starting a Manager build from synced dev."
  gh api --method POST "repos/${KSU_REPO}/dispatches" -f event_type=kernel-build-complete >/dev/null
  manager_run_id="$(wait_for_run "$MANAGER_WORKFLOW" repository_dispatch "$manager_baseline" 3600)"
  source_ref="$(gh run view "$manager_run_id" --repo "$KSU_REPO" --json headSha --jq .headSha)"
fi

rm -rf "$DOWNLOAD_DIR"
mkdir -p "$DOWNLOAD_DIR"
gh run download "$manager_run_id" --repo "$KSU_REPO" --name manager --dir "$DOWNLOAD_DIR"
apk_path="$(find "$DOWNLOAD_DIR" -type f -name '*.apk' -print -quit)"
if [[ -z "$apk_path" ]]; then
  echo "KernelSU-Next2 manager run $manager_run_id did not contain an APK." >&2
  exit 1
fi

caption="$(printf 'KernelSU-Next Manager APK\nSource: %s\nKernelSU-Next2 run: https://github.com/%s/actions/runs/%s' \
  "$source_ref" "$KSU_REPO" "$manager_run_id")"
python3 scripts/send-telegram-document.py "$apk_path" "$caption"
