#!/usr/bin/env bash
# mark-pr-opened.sh - hand a verified task to review without closing it.
#
# Opening a draft PR is not completion (docs/completion-policy.md). This
# script moves the task out of the claim queue to `status:needs-user`, clears
# the worker lock and retry markers, and records the PR URL. The issue stays
# open until the PR is merged and reviewed.
set -uo pipefail

REPO="${TASK_BOARD_REPO:-ons96/task-board}"
ISSUE=""
LOCK=""
PR_URL=""

usage() {
  echo "usage: mark-pr-opened.sh --issue N --lock LABEL --pr URL [--repo owner/name]" >&2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --issue) ISSUE="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --lock) LOCK="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --pr) PR_URL="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --repo) REPO="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --self-test) SELF_TEST=1; shift ;;
    *) echo "unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

handoff() {
  if ! [[ "${ISSUE:-}" =~ ^[0-9]+$ ]]; then
    echo "invalid or missing --issue" >&2
    return 2
  fi
  if ! [[ "${PR_URL:-}" =~ ^https://github\.com/ ]]; then
    echo "invalid or missing --pr (must be a github.com URL)" >&2
    return 2
  fi
  local args=(issue edit "$ISSUE" -R "$REPO" --remove-label status:in_progress --add-label status:needs-user)
  if [ -n "${LOCK:-}" ]; then
    args+=(--remove-label "$LOCK")
  fi
  local labels="" label
  labels="$(gh issue view "$ISSUE" -R "$REPO" --json labels --jq '.labels[].name' 2>/dev/null || true)"
  while IFS= read -r label; do
    case "$label" in
      lease:*|attempts:*|runner-fail:*|retry-exhausted) args+=(--remove-label "$label") ;;
    esac
  done <<< "$labels"
  gh "${args[@]}" >/dev/null || return 1
  gh issue comment "$ISSUE" -R "$REPO" --body \
    "Opened PR: ${PR_URL}

Awaiting review and merge. The task stays open in \`status:needs-user\` until the PR is merged." >/dev/null || return 1
}

if [ "${SELF_TEST:-0}" = "1" ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/bin"
  cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "$1 $2" = "issue view" ]; then
  printf '%s\n' "lease:1700000000" "attempts:2" "runner-fail:test" "status:in_progress"
fi
exit 0
STUB
  chmod +x "$tmp/bin/gh"
  export GH_LOG="$tmp/gh.log"
  PATH="$tmp/bin:$PATH" bash "$0" \
    --issue 1596 --lock locked-by:gha-1 \
    --pr https://github.com/ons96/task-board/pull/1600 >/dev/null 2>&1 \
    || { echo "FAIL: handoff command failed" >&2; exit 1; }
  grep -q "issue edit 1596" "$GH_LOG" \
    || { echo "FAIL: issue was not edited" >&2; exit 1; }
  grep -q -- "--add-label status:needs-user" "$GH_LOG" \
    || { echo "FAIL: task was not marked needs-user" >&2; exit 1; }
  grep -q -- "--remove-label status:in_progress" "$GH_LOG" \
    || { echo "FAIL: in_progress label was not removed" >&2; exit 1; }
  grep -q -- "--remove-label locked-by:gha-1" "$GH_LOG" \
    || { echo "FAIL: worker lock was not removed" >&2; exit 1; }
  grep -q -- "--remove-label lease:1700000000" "$GH_LOG" \
    || { echo "FAIL: lease label was not removed" >&2; exit 1; }
  grep -q -- "--remove-label attempts:2" "$GH_LOG" \
    || { echo "FAIL: attempts label was not removed" >&2; exit 1; }
  grep -q "issue comment 1596" "$GH_LOG" \
    || { echo "FAIL: PR URL comment was not posted" >&2; exit 1; }
  if grep -q "issue close" "$GH_LOG" || grep -q "status:done" "$GH_LOG"; then
    echo "FAIL: draft PR handoff closed or marked the task done" >&2
    exit 1
  fi
  if PATH="$tmp/bin:$PATH" bash "$0" --issue 1 --pr "not-a-url" >/dev/null 2>&1; then
    echo "FAIL: invalid PR URL accepted" >&2
    exit 1
  fi
  echo "mark-pr-opened self-test: ALL PASS"
  exit 0
fi

handoff
