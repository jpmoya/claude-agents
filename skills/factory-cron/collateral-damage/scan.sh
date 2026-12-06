#!/usr/bin/env bash
# Factory cron job #3 (software-factory-cron-addendum.md, "3. collateral damage against
# requirements"): finds last night's merged PRs for one repo so the calling agent (PROMPT.md) can
# look for cross-PR interaction bugs — two or more PRs in the window that, together, violate an
# acceptance criterion or documented rule neither PR's own diff would have broken alone. This
# script never calls an LLM and never files anything — it only does the mechanical part: "what
# merged since the last scan" and "record that the scan ran".
#
#   scan.sh <owner/repo> since       print the ISO-8601 timestamp of the last successful scan for
#                                    this repo (state file key last_scan_at), default 24h ago if
#                                    missing or null
#   scan.sh <owner/repo> merged      ONE `gh pr list` call: merged PRs since that timestamp,
#                                    including `body` (the PR body usually carries the `Closes #N`
#                                    / issue-number line this job needs to find the originating
#                                    issue), as the JSON array gh prints verbatim ([] when there
#                                    are none). Per-PR diffs (`gh pr diff <n>`) and per-issue
#                                    lookups (`gh issue view <n>`) are fetched separately by the
#                                    calling agent, not by this script, so this script itself
#                                    stays at one API call per run.
#   scan.sh <owner/repo> mark-done   write last_scan_at = now (UTC) to the state file
#
# Mechanical boundary only: it is the calling agent's job (PROMPT.md), not this script, to drop
# entries whose `headRefName` is `staging` or starts with `release/` — those are staging→main
# promotion merges that bundle diffs already reviewed individually when they first landed on
# staging, and reviewing them again as "cross-PR interaction" would just be re-reviewing the same
# merge twice.
#
# State file: $COLLATERAL_SCAN_STATE_DIR/<owner>-<repo>.json (default: state/ next to this
# script).
# Env: COLLATERAL_SCAN_STATE_DIR (tests), COLLATERAL_SCAN_NOW (epoch seconds, tests; fixes "now"
#      for mark-done and for the 24h-ago default so the test suite doesn't depend on the wall
#      clock).
#
# Known gaps (inherited/new, not fixed here):
# - Same `mark-done` timing gap as duplication-scan: it stamps when the agent *finishes*
#   reviewing, not when `merged` ran. A PR that merges after the `merged` call but before
#   `mark-done` falls before the new `last_scan_at` and the next run's `since` window skips it.
# - New gap specific to this job: only PRs merged within the *same* window are ever compared
#   against each other. Two PRs that interact but land in different nightly windows (A merges
#   11:59pm, B merges 12:01am the next night) are never looked at together.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE_DIR=${COLLATERAL_SCAN_STATE_DIR:-$HERE/state}

usage() {
  echo "usage: scan.sh <owner/repo> {since|merged|mark-done}" >&2
  exit 1
}

REPO=${1:-}
CMD=${2:-}

[[ -n "$REPO" && "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
case "$CMD" in since|merged|mark-done) ;; *) usage ;; esac

now_iso() {
  if [ -n "${COLLATERAL_SCAN_NOW:-}" ]; then
    jq -rn --argjson n "$COLLATERAL_SCAN_NOW" '$n|todate'
  else
    jq -rn 'now|todate'
  fi
}

state_file="$STATE_DIR/${REPO//\//-}.json"

since() {
  if [ -f "$state_file" ] && [ "$(jq -r '.last_scan_at // empty' "$state_file")" != "" ]; then
    jq -r '.last_scan_at' "$state_file"
  elif [ -n "${COLLATERAL_SCAN_NOW:-}" ]; then
    jq -rn --argjson n "$COLLATERAL_SCAN_NOW" '($n-86400)|todate'
  else
    jq -rn 'now-86400|todate'
  fi
}

case "$CMD" in
  since)
    since
    ;;
  merged)
    s=$(since)
    limit=500
    out=$(gh pr list --repo "$REPO" --state merged --search "merged:>=$s" \
      --json number,title,mergedAt,url,author,headRefName,body --limit "$limit") || exit $?
    count=$(jq 'length' <<<"$out")
    if [ "$count" -eq "$limit" ]; then
      echo "scan.sh: WARNING: $REPO returned exactly $limit merged PRs since $s — the list may be truncated; some PRs could be skipped by this scan." >&2
    fi
    echo "$out"
    ;;
  mark-done)
    mkdir -p "$STATE_DIR"
    ts=$(now_iso)
    jq -n --arg t "$ts" '{last_scan_at: $t}' > "$state_file"
    ;;
esac
