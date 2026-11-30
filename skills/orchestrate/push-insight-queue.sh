#!/bin/bash
# skills/orchestrate/push-insight-queue.sh — one-way seed push of the ranked insights backlog to the
# status page's Insights queue tab (POST /insights/queue/push).
#
# Reads benjis-content-engine/docs/research/seed-insights.md: the ranked table (rank, topic, evidence,
# Benji's angle) plus the seed examples (the buyer question for ranks that have one). The push only
# replaces the list of insights; approve/skip decisions made on the page are never touched by it.
# Ids are stable slugs derived from rank and topic, so a decision survives every re-push.
#
# Reuses the same host config and bearer token as push-learnings.sh (STATUS_PUSH_URL /
# STATUS_PUSH_TOKEN in ~/.claude/pipeline/config.local.sh). The endpoint is derived from the beat URL.
#
# Usage: push-insight-queue.sh [--dry-run] [path-to-seed-insights.md]
#   default path: $HOME/dev/benjis-content-engine/docs/research/seed-insights.md
#   --dry-run    print the snapshot JSON to stdout; no network call, no config needed
#
# Silent no-op (exit 0) when STATUS_PUSH_URL/STATUS_PUSH_TOKEN are not configured or the file is
# missing, the same fail-quiet rule as push-learnings.sh. Never prints the token.

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
  shift
fi
FILE="${1:-$HOME/dev/benjis-content-engine/docs/research/seed-insights.md}"

[ -f "$FILE" ] || exit 0

SNAPSHOT="$(python3 -I - "$FILE" <<'PY'
import datetime
import json
import re
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()

# Ranked table: "| 1 | Topic | Status | Evidence | Angle |" (the header and separator rows have no digit rank).
rows = []
for line in text.splitlines():
    m = re.match(r"^\|\s*(\d+)\s*\|(.+)\|\s*$", line)
    if not m:
        continue
    cells = [c.strip() for c in m.group(2).split("|")]
    if len(cells) < 4:
        continue
    rows.append({
        "rank": int(m.group(1)),
        "topic": cells[0],
        "evidence": cells[2],
        "angle": cells[3],
    })

# Seed examples: "**N. Title**", then "- Question: \"...\"", then "- Answer: ...". The takeaway is the
# first two sentences of the answer ("et al." is an abbreviation, not a sentence end).
examples = {}
for m in re.finditer(r'\*\*(\d+)\. [^*]+\*\*\s*\n- Question: "([^"]+)"\s*\n- Answer: ([^\n]+)', text):
    answer = m.group(3).strip().replace("et al.", "et al\x01")
    sentences = re.split(r'(?<=[.!?])\s+(?=[A-Z("])', answer)[:2]
    takeaway = " ".join(sentences).replace("et al\x01", "et al.").strip()
    examples[int(m.group(1))] = {"question": m.group(2).strip(), "takeaway": takeaway}


def slug(value):
    s = re.sub(r"[^a-z0-9]+", "-", value.lower()).strip("-")
    return s[:50].strip("-")


# Only insights with both a question and an answer are queued; the rest wait until they are written.
insights = []
for row in rows[:50]:
    example = examples.get(row["rank"])
    if not example or not example["question"] or not example["takeaway"]:
        continue
    evidence = [part.strip() for part in row["evidence"].split(";") if part.strip()]
    insights.append({
        "id": f"seed-{row['rank']:02d}-{slug(row['topic'])}",
        "rank": row["rank"],
        "title": row["topic"],
        "question": example["question"],
        "takeaway": example["takeaway"],
        "evidence": evidence[:10],
        "angle": row["angle"],
    })

snapshot = {
    "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "insights": insights,
}
print(json.dumps(snapshot, ensure_ascii=False))
PY
)" || exit 0

if [ "$DRY_RUN" = 1 ]; then
  printf '%s\n' "$SNAPSHOT"
  exit 0
fi

CONFIG="$HOME/.claude/pipeline/config.local.sh"
# shellcheck source=/dev/null
[ -f "$CONFIG" ] && . "$CONFIG"

[ -n "${STATUS_PUSH_URL:-}" ] && [ -n "${STATUS_PUSH_TOKEN:-}" ] || exit 0

QUEUE_URL="${STATUS_PUSH_URL%/beat}/insights/queue/push"

curl -sS -X POST --connect-timeout 3 --max-time 5 \
  -H "Authorization: Bearer ${STATUS_PUSH_TOKEN}" \
  -H 'Content-Type: application/json; charset=utf-8' \
  --data-binary "$SNAPSHOT" \
  -o /dev/null \
  "$QUEUE_URL" >/dev/null 2>&1

exit 0
