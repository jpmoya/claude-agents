#!/usr/bin/env bash
# Factory cron job #1 (software-factory-cron-addendum.md, "1. Duplication scan"): finds last night's
# merged-PR diffs for one repo so the calling agent (PROMPT.md) can judge them for new, undocumented
# code duplication. This script never calls an LLM and never files anything — it only does the
# mechanical part: "what changed since the last scan" and "record that the scan ran".
#
#   scan.sh <owner/repo> since       print the ISO-8601 timestamp of the last successful scan for
#                                    this repo (state file key last_scan_at), default 24h ago
#   scan.sh <owner/repo> diffs       ONE `gh pr list` call: merged PRs since that timestamp (fields
#                                    include headRefName so the agent can skip staging/release merge
#                                    PRs), as the JSON array gh prints verbatim ([] when there are
#                                    none). Per-PR diffs (`gh pr diff <n>`) are fetched separately by
#                                    the calling agent, not by this script, so this script itself
#                                    stays at one API call per run.
#   scan.sh <owner/repo> mark-done   write last_scan_at = now (UTC) to the state file
#
# State file: $DUP_SCAN_STATE_DIR/<owner>-<repo>.json (default: state/ next to this script).
# Env: DUP_SCAN_STATE_DIR (tests), DUP_SCAN_NOW (epoch seconds, tests; fixes "now" for mark-done and
#      for the 24h-ago default so the test suite doesn't depend on the wall clock).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE_DIR=${DUP_SCAN_STATE_DIR:-$HERE/state}

usage() {
  echo "usage: scan.sh <owner/repo> {since|diffs|mark-done}" >&2
  exit 1
}

REPO=${1:-}
CMD=${2:-}

[[ -n "$REPO" && "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
case "$CMD" in since|diffs|mark-done) ;; *) usage ;; esac

now_iso() {
  if [ -n "${DUP_SCAN_NOW:-}" ]; then
    jq -rn --argjson n "$DUP_SCAN_NOW" '$n|todate'
  else
    jq -rn 'now|todate'
  fi
}

state_file="$STATE_DIR/${REPO//\//-}.json"

since() {
  if [ -f "$state_file" ] && [ "$(jq -r '.last_scan_at // empty' "$state_file")" != "" ]; then
    jq -r '.last_scan_at' "$state_file"
  elif [ -n "${DUP_SCAN_NOW:-}" ]; then
    jq -rn --argjson n "$DUP_SCAN_NOW" '($n-86400)|todate'
  else
    jq -rn 'now-86400|todate'
  fi
}

case "$CMD" in
  since)
    since
    ;;
  diffs)
    s=$(since)
    limit=500
    out=$(gh pr list --repo "$REPO" --state merged --search "merged:>=$s" \
      --json number,title,mergedAt,url,author,headRefName --limit "$limit") || exit $?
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
