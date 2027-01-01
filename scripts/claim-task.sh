#!/usr/bin/env bash
# claim-task.sh - Atomically claim the highest-priority available task
#
# Usage: ./claim-task.sh [--worker ID] [--heartbeat SECONDS] [--scope SCOPE]
#
# Output (JSON): { "number": 42, "title": "...", "project": "...", "body": "..." }
# Exit 1 if no tasks available
#
# Locking: Uses locked-by:<worker-id> labels. Race conditions handled by
# re-reading the issue after labeling to confirm ownership.
#
# Stale detection: Run watchdog.sh separately. It detects workers that
# haven't updated their heartbeat within the timeout period and frees
# their tasks.
set -euo pipefail

TASK_BOARD_REPO="${TASK_BOARD_REPO:-ons96/task-board}"
WORKER_ID=""
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-300}"
TASK_ALLOWED_SCOPES="${TASK_ALLOWED_SCOPES:-cross-device}"
# Machine scopes: tag:device-<slug> may only be claimed by the machine whose
# hostname slug (or a TASK_DEVICE_IDS entry) matches <slug>. A GitHub runner
# will not match a real laptop's slug, so pinned work stays off it.
TASK_DEVICE_IDS="${TASK_DEVICE_IDS:-}"

device_slug() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

if [[ -z "$TASK_DEVICE_IDS" ]]; then
  TASK_DEVICE_IDS="$(device_slug "${HOSTNAME:-$(hostname 2>/dev/null || echo local)}")"
fi

# A project label must name a repo that exists. Without this preflight the
# claim is spent, the worker dies at "Checkout target repo" with
# "Repository not found", and the salvage step fails on a missing workspace.
# Observed 2026-11-02 on #1241 (project:oci-payg, no such repo).
repo_exists() {
  gh repo view "ons96/$1" --json name >/dev/null 2>&1
}

# Undo a claim taken before a preflight rejection.
release_claim() {
  gh issue edit "$1" -R "$TASK_BOARD_REPO" \
    --remove-label "status:in_progress" --add-label "status:new" \
    --remove-label "$2" >/dev/null 2>&1 || true
}

# Briefs that name a laptop-only path cannot be executed on a runner: the
# workspace is a fresh checkout of the project repo, so ~/CodingProjects/... and
# /home/<user>/... do not exist there. Observed 2026-11-17 on #833 and #840: the
# agent hit "File not found", produced nothing, and the run still went green.
host_path_refs() {
  printf '%s' "$1" | grep -oE '(~/(CodingProjects|\.[a-z]+)/[A-Za-z0-9._/-]+|/home/[a-z]+/[A-Za-z0-9._/-]+|/Users/[A-Za-z]+/[A-Za-z0-9._/-]+)' 2>/dev/null | sort -u | head -5 || true
}

scope_allowed() {
  local row="$1"
  local tags issue_scope device_scope id
  tags=$(echo "$row" | jq -r '.labels[].name | select(startswith("tag:")) | sub("^tag:";"")' 2>/dev/null || true)

  # A machine scope outranks every other tag: work pinned to another machine
  # must not be claimed even when the issue also says cross-device.
  device_scope=$(printf '%s\n' "$tags" | grep -E '^device-[a-z0-9][a-z0-9-]*$' \
    | grep -v '^device-local$' | head -1 || true)
  if [[ -n "$device_scope" ]]; then
    IFS=',' read -ra device_ids <<< "$TASK_DEVICE_IDS"
    for id in "${device_ids[@]}"; do
      if [[ "$(device_slug "$id")" == "${device_scope#device-}" ]]; then
        return 0
      fi
    done
    return 1
  fi

  issue_scope=$(printf '%s\n' "$tags" | grep -E '^(cross-device|device-local|vps-155|gateway-40|github-actions)$' | head -1 || true)

  if [[ -z "$issue_scope" || "$issue_scope" == "cross-device" ]]; then
    return 0
  fi

  IFS=',' read -ra allowed_scopes <<< "$TASK_ALLOWED_SCOPES"
  for allowed in "${allowed_scopes[@]}"; do
    if [[ "$allowed" == "$issue_scope" ]]; then
      return 0
    fi
  done

  return 1
}

if [[ "${1:-}" == "--self-test" ]]; then
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin"
  printf '#!/usr/bin/env bash\n[[ "$3" == "ons96/exists" ]] && exit 0\nexit 1\n' > "$tmp/bin/gh"
  chmod +x "$tmp/bin/gh"
  PATH="$tmp/bin:$PATH"
  repo_exists exists || { echo "FAIL: existing repo reported missing" >&2; exit 1; }
  repo_exists nope && { echo "FAIL: missing repo reported present" >&2; exit 1; }
  # Host-path detector (#1312)
  HITS=$(host_path_refs "edit ~/CodingProjects/scripts/sync-opencode-globals.sh please")
  [ -n "$HITS" ] || { echo "FAIL: host path not detected" >&2; exit 1; }
  HITS=$(host_path_refs "update scripts/install.sh in this repo")
  [ -z "$HITS" ] || { echo "FAIL: in-repo path falsely flagged: $HITS" >&2; exit 1; }
  HITS=$(host_path_refs "/home/osees/CodingProjects/vps/idle_guard.py")
  [ -n "$HITS" ] || { echo "FAIL: absolute host path not detected" >&2; exit 1; }
  # Race loss must drop our own lock label instead of leaving it stale on the
  # issue next to the winner's lock.
  cat > "$tmp/issue.json" <<'JSON'
[{"number":42,"title":"t","labels":[{"name":"status:new"},{"name":"priority:P9"},{"name":"project:exists"},{"name":"tag:cross-device"}],"body":"fix it"}]
JSON
  cat > "$tmp/bin/gh" <<GHSTUB
#!/usr/bin/env bash
echo "\$*" >> "$tmp/gh.log"
case "\$1 \$2" in
  "repo view") [[ "\$3" == "ons96/exists" ]] && exit 0; exit 1 ;;
  "issue list") case "\$*" in *priority:P9*) cat "$tmp/issue.json" ;; *) echo "[]" ;; esac; exit 0 ;;
  "issue view") echo "locked-by:other-worker"; exit 0 ;;
  *) exit 0 ;;
esac
GHSTUB
  printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"
  chmod +x "$tmp/bin/gh" "$tmp/bin/sleep"
  PATH="$tmp/bin:$PATH" bash "$0" --worker test-worker >/dev/null 2>&1 || true
  grep -q -- "issue edit 42 -R ons96/task-board --remove-label locked-by:test-worker" "$tmp/gh.log" \
    || { echo "FAIL: race loser left its lock label on the issue" >&2; exit 1; }

  # Parked and machine-scoped issues must not be touched by the runner.
  mkdir -p "$tmp/safety-bin"
  cat > "$tmp/safety-bin/gh" <<'GHSTUB2'
#!/usr/bin/env bash
echo "$*" >> "$GH_TMP/gh.log"
case "$1 $2" in
  "repo view") [[ "$3" == "ons96/exists" ]] && exit 0; exit 1 ;;
  "issue list") cat "$GH_TMP/claim-issue.json"; exit 0 ;;
  "issue view")
    if [[ "$*" == *"--json labels"* ]]; then
      if [ -f "$GH_TMP/lock.txt" ]; then cat "$GH_TMP/lock.txt"; else echo "locked-by:test-worker"; fi
    else
      cat "$GH_TMP/claim-issue.json"
    fi
    exit 0 ;;
  *) exit 0 ;;
esac
GHSTUB2
  chmod +x "$tmp/safety-bin/gh"
  export GH_TMP="$tmp"
  write_claim_issue() {
    local number="$1"; shift
    local labels='[{"name":"status:new"},{"name":"priority:P9"},{"name":"project:exists"},{"name":"tag:cross-device"}'
    local extra
    for extra in "$@"; do labels+=",{\"name\":\"$extra\"}"; done
    labels+=']'
    printf '[{"number":%s,"title":"t","labels":%s,"body":"fix it"}]' "$number" "$labels" > "$tmp/claim-issue.json"
  }
  run_claim() { PATH="$tmp/safety-bin:$tmp/bin:$PATH" bash "$0" --worker test-worker 2>/dev/null; }

  : > "$tmp/gh.log"
  write_claim_issue 50 "tag:human-blocker"
  OUT=$(run_claim || true)
  [ -z "$OUT" ] || { echo "FAIL: claimed a human-blocker task" >&2; exit 1; }
  ! grep -q -- "--add-label locked-by:test-worker" "$tmp/gh.log" \
    || { echo "FAIL: human-blocker issue was edited" >&2; exit 1; }

  : > "$tmp/gh.log"
  write_claim_issue 52 "status:needs-user"
  OUT=$(run_claim || true)
  [ -z "$OUT" ] || { echo "FAIL: claimed a status:needs-user task" >&2; exit 1; }

  : > "$tmp/gh.log"
  write_claim_issue 51 "tag:device-other-laptop"
  OUT=$(TASK_DEVICE_IDS=this-laptop run_claim || true)
  [ -z "$OUT" ] || { echo "FAIL: claimed a task pinned to another machine" >&2; exit 1; }
  rm -f "$tmp/lock.txt"
  OUT=$(TASK_DEVICE_IDS=other-laptop run_claim || true)
  printf '%s' "$OUT" | grep -q '"number":51' \
    || { echo "FAIL: matching machine could not claim device-scoped task" >&2; exit 1; }

  echo "claim-task self-test OK"
  exit 0
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --worker) WORKER_ID="$2"; shift 2 ;;
    --heartbeat) HEARTBEAT_INTERVAL="$2"; shift 2 ;;
    --scope) TASK_ALLOWED_SCOPES="$2"; shift 2 ;;
    *) shift ;;
  esac
done

if [[ -z "$WORKER_ID" ]]; then
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    WORKER_ID="gha-${GITHUB_RUN_ID:-unknown}"
  elif [[ -n "${HOSTNAME:-}" ]]; then
    WORKER_ID="local-${HOSTNAME}"
  else
    WORKER_ID="local-$$"
  fi
fi

PRIORITY_ORDER=("priority:P0" "priority:P1" "priority:P2" "priority:P3" "priority:P4" "priority:P5" "priority:P6" "priority:P7" "priority:P8" "priority:P9")

for prio_label in "${PRIORITY_ORDER[@]}"; do
  ISSUES=$(gh issue list -R "$TASK_BOARD_REPO" \
    --label "status:new" \
    --label "$prio_label" \
    --json number,title,labels,body \
    --limit 10 2>/dev/null || echo "[]")

  COUNT=$(echo "$ISSUES" | jq 'length')
  if [[ "$COUNT" -eq 0 ]]; then
    continue
  fi

  INDEX=0
  while IFS= read -r row; do
    [[ -z "$row" ]] && continue
    if ! scope_allowed "$row"; then
      continue
    fi
    # Skip issues that already used up their retries, are parked for a person,
    # or already carry another status/lock.
    if echo "$row" | jq -e '[.labels[].name] | any(. == "retry-exhausted" or . == "status:blocked" or . == "status:needs-user" or . == "status:in_progress" or . == "status:done" or . == "tag:human-blocker" or startswith("blocked-by:") or startswith("locked-by:"))' >/dev/null; then
      continue
    fi
    ISSUE_NUM=$(echo "$row" | jq -r '.number')
    ISSUE_TITLE=$(echo "$row" | jq -r '.title')
    ISSUE_BODY=$(echo "$row" | jq -r '.body')

    LOCK_LABEL="locked-by:${WORKER_ID}"

    gh label create "$LOCK_LABEL" -R "$TASK_BOARD_REPO" --color "BFD4F2" >/dev/null 2>&1 || true

    gh issue edit "$ISSUE_NUM" -R "$TASK_BOARD_REPO" \
      --add-label "status:in_progress" \
      --add-label "$LOCK_LABEL" \
      --remove-label "status:new" >/dev/null 2>&1 || continue

    sleep 2

    CURRENT_LOCK=$(gh issue view "$ISSUE_NUM" -R "$TASK_BOARD_REPO" \
      --json labels --jq '.labels[] | select(.name | startswith("locked-by:")) | .name' 2>/dev/null || echo "")

    if [[ "$CURRENT_LOCK" != "$LOCK_LABEL" ]]; then
      # Lost the race: remove our own lock label so it does not stay stale on
      # the issue next to the winner's lock.
      gh issue edit "$ISSUE_NUM" -R "$TASK_BOARD_REPO" \
        --remove-label "$LOCK_LABEL" >/dev/null 2>&1 || true
      echo "Issue #$ISSUE_NUM already claimed by $CURRENT_LOCK, skipping" >&2
      continue
    fi

    PROJECT="unknown"
    for lbl in $(echo "$row" | jq -r '.labels[].name'); do
      if [[ "$lbl" == project:* ]]; then
        PROJECT="${lbl#project:}"
        break
      fi
    done
    if [[ "$PROJECT" == "unknown" ]]; then
      echo "Issue #$ISSUE_NUM has no project label, skipping" >&2
      release_claim "$ISSUE_NUM" "$LOCK_LABEL"
      continue
    fi
    if ! repo_exists "$PROJECT"; then
      echo "Issue #$ISSUE_NUM project '$PROJECT' has no repo ons96/$PROJECT, skipping" >&2
      release_claim "$ISSUE_NUM" "$LOCK_LABEL"
      continue
    fi
    # Flag briefs that name machine-local paths (#1312). Refusing outright would
    # drop ~19% of the queue, including work that legitimately needs a workstation,
    # so annotate the issue and let the worker decide. Measured 2026-11-17: 21 of
    # 112 open issues match this pattern.
    HOST_PATHS=$(host_path_refs "$ISSUE_BODY")
    if [[ -n "$HOST_PATHS" ]]; then
      echo "Issue #$ISSUE_NUM brief names host-only paths (annotating):" >&2
      echo "$HOST_PATHS" >&2
      gh issue comment "$ISSUE_NUM" -R "$TASK_BOARD_REPO" --body "$(cat <<EOF
Worker notice: this brief names path(s) outside the checked-out repo.

    $HOST_PATHS

The worker only has ons96/$PROJECT under workspace/, so those paths do not
exist there. If the work genuinely needs them, the file must be moved into the
repo first; otherwise expect a partial or no-change run.
EOF
)" >/dev/null 2>&1 || true
    fi

    # Timestamped lease (#937): record an unambiguous acquisition marker so
    # sweeps free half-alive workers by lease age instead of guessing from
    # updatedAt. Fresh leases are never released; workers release/renew.
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    LEASE_LABEL="$(bash "$SCRIPT_DIR/lock-lease.sh" --mark 2>/dev/null || true)"
    if [[ -n "$LEASE_LABEL" ]]; then
      gh label create "$LEASE_LABEL" -R "$TASK_BOARD_REPO" --color "BFD4F2" >/dev/null 2>&1 || true
      gh issue edit "$ISSUE_NUM" -R "$TASK_BOARD_REPO" \
        --add-label "$LEASE_LABEL" >/dev/null 2>&1 || true
    fi

    gh issue comment "$ISSUE_NUM" -R "$TASK_BOARD_REPO" \
      --body "Claimed by \`${WORKER_ID}\` at $(date -u '+%Y-%m-%dT%H:%M:%SZ')" >/dev/null 2>&1 || true

    echo "$row" | jq -c \
      --arg worker "$WORKER_ID" \
      --arg project "$PROJECT" \
      --arg host_paths "${HOST_PATHS:-}" \
      '. + {worker: $worker, project: $project, host_paths: $host_paths}'

    exit 0
    INDEX=$((INDEX + 1))
  done < <(echo "$ISSUES" | jq -c '.[]')
done

echo "No available tasks" >&2
exit 1
