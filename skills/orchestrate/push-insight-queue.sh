#!/bin/bash
# skills/orchestrate/push-insight-queue.sh — one-way seed push of a brand's ranked insights backlog to the
# status page's Insights queue tab (POST /insights/queue/push[?brand=<b>]).
#
# Reads the brand's seed-insights.md: the ranked table (rank, topic, evidence, the brand's angle) plus the seed
# examples (the buyer question for ranks that have one). The push only replaces that brand's list of insights;
# approve/skip decisions made on the page are never touched by it. Ids are stable slugs derived from rank and
# topic, so a decision survives every re-push.
#
# Reuses the same host config and bearer token as push-learnings.sh (STATUS_PUSH_URL /
# STATUS_PUSH_TOKEN in ~/.claude/pipeline/config.local.sh). The endpoint is derived from the beat URL.
#
# Usage: push-insight-queue.sh [--dry-run] [--all-ranked] [--brand <b>] [path-to-seed-insights.md]
#   --all-ranked the weekly engine run's form (content/engine/run-blog.sh, every run). Queues every ranked row of the
#                table, not only the rows with a seed example. A row with no example gets its question from its
#                topic and its takeaway from the brand's angle (the table's own text, no new facts); the blog-writer
#                still researches the post and a person approves each item on the status page before it is written.
#                Without the flag the output is unchanged from before #874 (only rows with an example), so the
#                byte-identical contract for the benjis request still holds.
#   --brand <b>  the brand profile (content/brands/<b>), default benjis. The seed path defaults to the profile's
#                seed_file (relative to ~/dev, read through content/engine/profile.py); an explicit path wins.
#                The request gets ?brand=<b> only when <b> is not benjis, so the benjis push is the same request
#                as before brands existed (#874); the status page maps no brand to benjis.
#   --dry-run    print the snapshot JSON to stdout; no network call, no config needed
#
# Silent no-op (exit 0) when STATUS_PUSH_URL/STATUS_PUSH_TOKEN are not configured, or when the benjis seed file
# is missing, the same fail-quiet rule as push-learnings.sh (unchanged from before #874). Exit 2, with a message on
# stderr and nothing pushed, on a usage error: an unknown flag, a bad brand name, a brand whose profile cannot be
# read or has no seed_file, or a missing seed file for a brand other than benjis. Never prints the token.

DEFAULT_BRAND=benjis
DRY_RUN=0
ALL_RANKED=0
BRAND=$DEFAULT_BRAND
FILE=""
usage() { echo "usage: push-insight-queue.sh [--dry-run] [--all-ranked] [--brand <b>] [path-to-seed-insights.md]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --all-ranked) ALL_RANKED=1 ;;
    --brand) [ $# -ge 2 ] || usage; BRAND=$2; shift ;;
    --brand=*) BRAND=${1#--brand=} ;;
    -*) usage ;;
    *) [ -z "$FILE" ] || usage; FILE=$1 ;;
  esac
  shift
done
# Same pattern as the status page's brand check (status-page/src/insight-queue.js INSIGHT_BRAND_RE).
[[ "$BRAND" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || { echo "push-insight-queue.sh: bad brand '$BRAND'" >&2; exit 2; }

if [ -z "$FILE" ]; then
  # The profile's seed_file, relative to ~/dev (benjis: benjis-content-engine/docs/research/seed-insights.md,
  # the pre-#874 default path).
  REPO_DIR=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
  # profile.py names the failing field on stderr itself; a brand that has no readable profile is a usage error,
  # not a quiet success.
  if ! SEED_REL="$(set -o pipefail; python3 -I "$REPO_DIR/content/engine/profile.py" "$BRAND" \
    | python3 -I -c 'import json, sys; v = json.load(sys.stdin).get("seed_file"); print(v if isinstance(v, str) else "")' \
      2>/dev/null)"; then
    echo "push-insight-queue.sh: cannot read the brand profile '$BRAND' (content/brands/$BRAND/profile.yml); nothing pushed" >&2
    exit 2
  fi
  case "$SEED_REL" in
    "") echo "push-insight-queue.sh: brand profile '$BRAND' has no seed_file; nothing pushed" >&2; exit 2 ;;
    /*) FILE=$SEED_REL ;;
    *) FILE="$HOME/dev/$SEED_REL" ;;
  esac
fi

if [ ! -f "$FILE" ]; then
  # benjis keeps the pre-#874 rule: a missing seed file is a silent no-op. Another brand says what is missing.
  [ "$BRAND" = "$DEFAULT_BRAND" ] && exit 0
  echo "push-insight-queue.sh: no seed file for brand '$BRAND' at $FILE; nothing pushed" >&2
  exit 2
fi

SNAPSHOT="$(python3 -I - "$FILE" "$ALL_RANKED" <<'PY'
import datetime
import json
import re
import sys

path = sys.argv[1]
all_ranked = sys.argv[2] == "1"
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


# Only insights with both a question and an answer are queued, unless --all-ranked: then a row without an example
# takes its question from its topic and its takeaway from the brand's angle (text already in the table, no new facts).
insights = []
for row in rows[:50]:
    example = examples.get(row["rank"])
    if not example or not example["question"] or not example["takeaway"]:
        if not all_ranked or not row["topic"] or not row["angle"]:
            continue
        title = row["topic"]
        example = {
            "question": "What should office managers know about " + title[:1].lower() + title[1:] + "?",
            "takeaway": row["angle"].rstrip(".") + ".",
        }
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
[ "$BRAND" = "$DEFAULT_BRAND" ] || QUEUE_URL="${QUEUE_URL}?brand=${BRAND}"

curl -sS -X POST --connect-timeout 3 --max-time 5 \
  -H "Authorization: Bearer ${STATUS_PUSH_TOKEN}" \
  -H 'Content-Type: application/json; charset=utf-8' \
  --data-binary "$SNAPSHOT" \
  -o /dev/null \
  "$QUEUE_URL" >/dev/null 2>&1

exit 0
