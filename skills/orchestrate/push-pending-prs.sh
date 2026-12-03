#!/bin/bash
# skills/orchestrate/push-pending-prs.sh — the status page's Pending PRs tab (GET /prs): lists the open PRs of each repo in
# scripts/ci-metrics.repos (the committed cross-repo list ci-metrics.sh and ci-queue-collect.sh already read) and POSTs one
# snapshot to POST /prs/push, which replaces KV key prs:pending:items wholesale. No Slack message: the tab replaces the planned
# open-PR Slack digest (JP, 2026-12-03).
#
# Called backgrounded from the supervisor tick (supervisor.sh), only where PENDING_PRS_PUSH_ENABLED=1 (default 0; exactly ONE host
# sets it in config.local.sh, the one with STATUS_PUSH_URL/STATUS_PUSH_TOKEN and a `gh` login). The tick runs every 2 min; this
# script throttles itself:
#   - at most one successful push per PENDING_PRS_PUSH_INTERVAL_SECS (default 10800, 3 h: 8 pushes/day), stamp $PIPE/pending-prs/last-ok
#   - at most one attempt per PENDING_PRS_PUSH_RETRY_SECS (default 1800) after a failure, stamp $PIPE/pending-prs/last-attempt
# GitHub budget: one `gh pr list` per repo per run, with every field the page needs (CI rollup and review decision included), so no
# per-PR follow-up call; `gh` here is gh-budget.sh's wrapper (sourced by config.sh) at GH_CLASS=optional, so a low quota skips the run.
# KV budget: 8 writes/day against the free tier's 1,000 (shared with the beats: Mac 550 + VM 450 caps).
#
# One repo failing aborts the whole run (nothing posted): a wholesale replace would otherwise silently drop that repo's PRs from the
# page. The page's stale note (9 h, three missed runs) is what surfaces a collector that keeps failing.
# The scheduler/benjis-ops-tool alias in the repo list means one repo answers twice: PRs are grouped by the repo in their own URL
# and deduped by URL. A repo with no open PRs keeps the name it is listed under (an empty list carries no URL), so while that repo
# has nothing open the alias shows as a second empty section; resolving it would cost one more call per empty repo.
#
# Usage: push-pending-prs.sh [--dry-run] [--now]
#   --dry-run  print the snapshot JSON to stdout; no POST, no stamps, no enable/throttle check (the gh reads still run)
#   --now      skip the throttle (the enable flag and the config still apply)
# Exit 0: pushed, skipped (disabled, throttled, unconfigured) or dry-run. Exit 1: a gh read, the build or the POST failed (one log
# line in $LOGDIR/pending-prs-push.log, never the token or command output). Exit 2: usage error. Bash 3.2 safe.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

DRY_RUN=0; NOW_FLAG=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    --now) NOW_FLAG=1 ;;
    *) echo "usage: push-pending-prs.sh [--dry-run] [--now]" >&2; exit 2 ;;
  esac
done

source "$HERE/config.sh"
GH_CLASS=optional; export GH_CLASS

REPOS_FILE="${PENDING_PRS_REPOS_FILE:-$HERE/../../scripts/ci-metrics.repos}"
INTERVAL="${PENDING_PRS_PUSH_INTERVAL_SECS:-10800}"
RETRY="${PENDING_PRS_PUSH_RETRY_SECS:-1800}"
PR_LIMIT="${PENDING_PRS_LIMIT:-100}"
STATE_DIR="$PIPE/pending-prs"
PP_LOG="$LOGDIR/pending-prs-push.log"

pp_log() { mkdir -p "$LOGDIR" 2>/dev/null; printf '%s %s\n' "$(date +%s)" "$*" >> "$PP_LOG" 2>/dev/null || true; }
pp_num() { local v; v=$(head -n 1 "$1" 2>/dev/null) || v=""; case "$v" in ''|*[!0-9]*) v=0 ;; esac; printf '%s' "$v"; }

if [ "$DRY_RUN" = 0 ]; then
  [ "${PENDING_PRS_PUSH_ENABLED:-0}" = 1 ] || exit 0
  [ -n "${STATUS_PUSH_URL:-}" ] && [ -n "${STATUS_PUSH_TOKEN:-}" ] || exit 0
  mkdir -p "$STATE_DIR" 2>/dev/null && [ -w "$STATE_DIR" ] || exit 0
  NOW=$(date +%s)
  if [ "$NOW_FLAG" = 0 ]; then
    [ $((NOW - $(pp_num "$STATE_DIR/last-ok"))) -ge "$INTERVAL" ] || exit 0
    [ $((NOW - $(pp_num "$STATE_DIR/last-attempt"))) -ge "$RETRY" ] || exit 0
  fi
  printf '%s\n' "$NOW" > "$STATE_DIR/last-attempt" 2>/dev/null
fi

[ -r "$REPOS_FILE" ] || { pp_log "failed step=repos-file"; echo "push-pending-prs: repo list not readable" >&2; exit 1; }
REPOS=$(grep -E '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+[[:space:]]*$' "$REPOS_FILE" | sed 's/[[:space:]]//g')

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pending-prs.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT

i=0
for repo in $REPOS; do
  i=$((i + 1))
  printf '%s\n' "$repo" > "$WORK/$i.repo"
  if ! gh pr list --repo "$repo" --state open --limit "$PR_LIMIT" \
      --json number,title,url,author,createdAt,isDraft,reviewDecision,statusCheckRollup > "$WORK/$i.json" 2>/dev/null </dev/null; then
    pp_log "failed step=gh-pr-list repo=$repo"
    echo "push-pending-prs: could not list open PRs for $repo; nothing posted" >&2
    exit 1
  fi
done

SNAPSHOT=$(python3 -I - "$WORK" "$i" <<'PY'
import datetime, json, re, sys

work, count = sys.argv[1], int(sys.argv[2])
URL_RE = re.compile(r"^https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)$")
FAILING = {"FAILURE", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"}
PENDING_STATES = {"PENDING", "EXPECTED"}


def ci_status(rollup):
    # One enum per PR; raw check names never leave this process. A cancelled run (usually superseded by a newer push) is not a failure.
    if not rollup:
        return "none"
    pending = False
    for c in rollup:
        conclusion = (c.get("conclusion") or "").upper()
        state = (c.get("state") or "").upper()          # StatusContext
        status = (c.get("status") or "").upper()        # CheckRun
        if conclusion in FAILING or state in FAILING:
            return "failing"
        if state in PENDING_STATES or (c.get("__typename") == "CheckRun" and status and status != "COMPLETED"):
            pending = True
    return "pending" if pending else "passing"


REVIEW = {"APPROVED": "approved", "CHANGES_REQUESTED": "changes_requested", "REVIEW_REQUIRED": "review_required"}

groups = {}   # canonical repo (lower) -> {"repo": name, "prs": [...]}
order = []
seen_urls = set()
for n in range(1, count + 1):
    listed = open(f"{work}/{n}.repo").read().strip()
    prs = json.load(open(f"{work}/{n}.json"))
    if not isinstance(prs, list):
        raise SystemExit("unexpected gh output")
    if not prs:
        key = listed.lower()
        if key not in groups:
            groups[key] = {"repo": listed, "prs": []}
            order.append(key)
        continue
    for p in prs:
        url = p.get("url") or ""
        m = URL_RE.match(url)
        if not m or url in seen_urls:
            continue
        seen_urls.add(url)
        canon = m.group(1)
        key = canon.lower()
        if key not in groups:
            groups[key] = {"repo": canon, "prs": []}
            order.append(key)
        author = p.get("author") or {}
        login = author.get("login") if isinstance(author, dict) else None
        groups[key]["prs"].append({
            "number": p.get("number"),
            "title": p.get("title"),
            "url": url,
            "author": login,
            "created_at": p.get("createdAt"),
            "ci_status": ci_status(p.get("statusCheckRollup") or []),
            "review_state": REVIEW.get(p.get("reviewDecision") or "", "none"),
            "is_draft": p.get("isDraft") is True,
        })

snapshot = {
    "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "repos": [groups[k] for k in order],
}
print(json.dumps(snapshot, ensure_ascii=False, separators=(",", ":")))
PY
) || { pp_log "failed step=build"; echo "push-pending-prs: could not build the snapshot; nothing posted" >&2; exit 1; }

if [ "$DRY_RUN" = 1 ]; then
  printf '%s\n' "$SNAPSHOT"
  exit 0
fi

PRS_URL="${STATUS_PUSH_URL%/beat}/prs/push"
STATUS=$(printf '%s' "$SNAPSHOT" | curl -sS -X POST --connect-timeout 3 --max-time 15 \
  -H "Authorization: Bearer ${STATUS_PUSH_TOKEN}" \
  -H 'Content-Type: application/json; charset=utf-8' \
  --data-binary @- \
  -o /dev/null -w '%{http_code}' \
  "$PRS_URL" 2>/dev/null)

if [ "$STATUS" != "204" ]; then
  pp_log "failed step=post http=${STATUS:-none}"
  echo "push-pending-prs: status page answered ${STATUS:-no response}" >&2
  exit 1
fi
printf '%s\n' "$(date +%s)" > "$STATE_DIR/last-ok" 2>/dev/null
pp_log "ok repos=$i"
exit 0
