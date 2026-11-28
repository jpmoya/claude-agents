#!/bin/bash
# skills/orchestrate/push-insights.sh — one-way push of the content engine's generated insights to
# the status page's Insights tab (POST /insights/push).
#
# Reads public.content_items from the content_engine database on the VM (host clog-exec, port 5433)
# with one SELECT, over ssh, and POSTs the full list as a JSON snapshot. The read is read-only: no
# write statement is sent, and the database is never modified. The Mac only holds the ssh alias and
# the status-page token; the Worker never touches the database.
#
# Usage: push-insights.sh [--dry-run]
#   --dry-run  print the snapshot JSON to stdout; no status-page call (the ssh read still runs)
#
# Same host config and bearer token as push-learnings.sh (STATUS_PUSH_URL / STATUS_PUSH_TOKEN in
# ~/.claude/pipeline/config.local.sh). Without them, a normal run is a silent no-op (exit 0), the same
# fail-quiet rule as push-learnings.sh. Never invoked by the pipeline itself; not scheduled here.

set -u

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

CONFIG="$HOME/.claude/pipeline/config.local.sh"
[ -f "$CONFIG" ] && . "$CONFIG"

if [ "$DRY_RUN" -eq 0 ]; then
  [ -n "${STATUS_PUSH_URL:-}" ] && [ -n "${STATUS_PUSH_TOKEN:-}" ] || exit 0
fi

SQL="select coalesce(json_agg(x), '[]'::json) from (select id, title, kind, status, created_at, body_md, citations from content_items order by created_at desc nulls last limit 200) x"

ITEMS=$(ssh -o BatchMode=yes -o ConnectTimeout=10 clog-exec \
  "sudo -u postgres psql -p 5433 -d content_engine -At -v ON_ERROR_STOP=1 -c \"$SQL\"" 2>/dev/null) || {
  echo "push-insights: could not read content_items over ssh" >&2
  exit 1
}

case "$ITEMS" in
  \[*) ;;
  *) echo "push-insights: unexpected query output" >&2; exit 1 ;;
esac

GENERATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
PAYLOAD="{\"generated_at\":\"${GENERATED_AT}\",\"items\":${ITEMS}}"

if [ "$DRY_RUN" -eq 1 ]; then
  printf '%s\n' "$PAYLOAD"
  exit 0
fi

INSIGHTS_URL="${STATUS_PUSH_URL%/beat}/insights/push"

STATUS=$(printf '%s' "$PAYLOAD" | curl -sS -X POST --connect-timeout 3 --max-time 10 \
  -H "Authorization: Bearer ${STATUS_PUSH_TOKEN}" \
  -H 'Content-Type: application/json' \
  --data-binary @- \
  -o /dev/null -w '%{http_code}' \
  "$INSIGHTS_URL" 2>/dev/null)

if [ "$STATUS" != "204" ]; then
  echo "push-insights: status page answered ${STATUS:-no response}" >&2
  exit 1
fi
exit 0
