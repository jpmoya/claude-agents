#!/usr/bin/env bash
# Factory cron job #1 (software-factory-cron-addendum.md, "4. Open-PR digest to Slack"):
# lists open PRs across the tracked repos with CI/review/age status, as text ready to post to Slack.
# One gh call per repo per run (shared API-rate-limit rule), no polling or loop.
set -euo pipefail

REPOS=(
  "Benjis-Plants/benjis-ops-tool"
  "Benjis-Plants/benjis-sales-tool"
  "jpmoya/claude-agents"
)

now_epoch=$(date -u +%s)

age_days() {
  local iso="$1"
  local then
  then=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null || date -u -d "$iso" +%s)
  echo $(( (now_epoch - then) / 86400 ))
}

for repo in "${REPOS[@]}"; do
  json=$(gh pr list --repo "$repo" --state open --json number,title,createdAt,isDraft,reviewDecision,statusCheckRollup --limit 50)
  count=$(jq 'length' <<<"$json")

  echo "*${repo}* — ${count} open PR$([ "$count" = 1 ] && echo "" || echo "s")"

  if [ "$count" -eq 0 ]; then
    continue
  fi

  jq -r '.[] | @base64' <<<"$json" | while read -r row; do
    pr=$(echo "$row" | base64 --decode)
    number=$(jq -r '.number' <<<"$pr")
    title=$(jq -r '.title' <<<"$pr")
    created=$(jq -r '.createdAt' <<<"$pr")
    draft=$(jq -r '.isDraft' <<<"$pr")
    review=$(jq -r '.reviewDecision | if . == null or . == "" then "PENDING" else . end' <<<"$pr")
    # CheckRun: conclusion set only once status=="COMPLETED" (else status carries IN_PROGRESS/QUEUED).
    # StatusContext (legacy commit statuses): state carries SUCCESS/PENDING/ERROR/FAILURE, no conclusion/status.
    rollup=$(jq -r '[.statusCheckRollup[]? | (.conclusion // .status // .state)] | if length == 0 then "NONE" elif any(. == "FAILURE" or . == "ERROR" or . == "TIMED_OUT" or . == "CANCELLED") then "RED" elif any(. == "PENDING" or . == "IN_PROGRESS" or . == "QUEUED" or . == null) then "PENDING" else "GREEN" end' <<<"$pr")

    days=$(age_days "$created")
    draft_tag=""
    [ "$draft" = "true" ] && draft_tag=" [draft]"

    echo "  • #${number} ${title}${draft_tag} — CI: ${rollup}, review: ${review}, ${days}d old"
  done
done
