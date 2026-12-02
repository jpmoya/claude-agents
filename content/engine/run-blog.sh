#!/bin/bash
# Weekly Benji's blog run (fully automated, JP 2026-12-01: draft, checks, PR, green CI, merge, live check, social scheduler; no human approval), run on the VM by cron (13:00 and 14:00 UTC on Mondays; those two
# hours cover 09:xx America/Toronto in both EDT and EST). The gate below proceeds only when:
#   - Toronto local time is Monday, hour 09
#   - this Toronto day has no run logged yet
#   - no blog post was published in the last 6 days (Toronto dates: today-6 .. today)
# "Published" = a content/blog/*.mdx on origin/main of benjis-newwebsite whose frontmatter date is
# within the window (future dates ignored), or a "result":"published" line in the autopublish log.
# Flags: --dry-run  evaluate the gate and print the decision; never starts claude. With BLOG_DRY_RUNLOG=<fixture jsonl>
#        it also runs the merge-and-confirm-live phase that follows claude, in dry-run (no merge, no Buffer write).
#        BLOG_GATE_NOW="YYYY-MM-DD HH:MM" (Toronto local) overrides the clock; honoured only with --dry-run.
set -u
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
export TZ=UTC
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
LOG="$HOME/logs/blog-autopublish/cron.log"; mkdir -p "$(dirname "$LOG")"
SKILL="$HOME/.claude/scheduled-tasks/daily-blog-autopublish/SKILL.md"
SITE="$HOME/dev/benjis-newwebsite"
RUNLOG="$HOME/dev/benjis-content-engine/pipeline/state/daily-autopublish-log.jsonl"
CUT=6

if [ "$DRY" = 1 ] && [ -n "${BLOG_GATE_NOW:-}" ]; then
  NOW="$(TZ=America/Toronto date -d "$BLOG_GATE_NOW" +%s)" || { echo "bad BLOG_GATE_NOW"; exit 2; }
else
  NOW="$(date +%s)"
fi
tt() { TZ=America/Toronto date -d "@$1" "+$2"; }
T_DATE="$(tt "$NOW" %F)"; T_HOUR="$(tt "$NOW" %H)"; T_DOW="$(tt "$NOW" %u)"
FROM="$(tt $((NOW - CUT*86400)) %F)"

say() { if [ "$DRY" = 1 ]; then echo "$*"; else echo "== $(date -u +%FT%TZ) $*" >> "$LOG"; fi; }
closed() { say "gate closed: $1"; exit 0; }

[ "$T_DOW" = 1 ]    || closed "Toronto day is not Monday (dow=$T_DOW, $T_DATE)"
[ "$T_HOUR" = 09 ]  || closed "Toronto hour is $T_HOUR, not 09"
if [ -f "$RUNLOG" ] && grep -E "\"run\": ?\"daily\"" "$RUNLOG" | grep -qE "\"date\": ?\"$T_DATE\""; then
  closed "already ran on $T_DATE"
fi

# newest published date in the window
timeout 90 git -C "$SITE" fetch -q origin main 2>/dev/null || say "note: git fetch failed, using local origin/main"
DATES="$(git -C "$SITE" grep -h -E '^date: ' origin/main -- 'content/blog/*.mdx' 2>/dev/null | sed -E 's/^date: *"?([0-9-]{10}).*/\1/' | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')" \
  || true
[ -n "$DATES" ] || closed "cannot read blog post dates from origin/main (fail closed)"
if [ -f "$RUNLOG" ]; then
  LOGD="$(grep -E '"result": ?"published"' "$RUNLOG" | sed -nE 's/.*"date": ?"([0-9]{4}-[0-9]{2}-[0-9]{2})".*/\1/p')"
  DATES="$(printf '%s\n%s\n' "$DATES" "$LOGD")"
fi
RECENT="$(printf '%s\n' "$DATES" | awk -v f="$FROM" -v t="$T_DATE" 'NF && $0>=f && $0<=t' | sort | tail -1)"
[ -z "$RECENT" ] || closed "a post was published on $RECENT (window $FROM..$T_DATE)"

# Post-Claude phase (runs in this wrapper, not in the claude -p call, which cannot wait out CI): merge when the daily
# line says pr_opened with no holds, confirm live, run the social scheduler, log a "run":"publish" line.
post_phase() {
  local plog="$1" out rc pr slug qid prurl res live
  out="$(python3 -I - "$plog" "$T_DATE" <<'PY'
import json, re, sys
rows = []
for l in open(sys.argv[1]):
    try: d = json.loads(l)
    except Exception: continue
    if d.get("run") == "daily" and d.get("date") == sys.argv[2]: rows.append(d)
if not rows: print("SKIP no daily log line for today"); sys.exit(0)
d = rows[-1]; m = re.search(r"/pull/(\d+)", str(d.get("pr_url") or ""))
if d.get("result") != "pr_opened": print("SKIP result is %r" % d.get("result"))
elif d.get("holds"): print("SKIP holds: %s" % "; ".join(map(str, d["holds"])))
elif not m or not d.get("slug"): print("SKIP no PR number or slug")
else: print("GO %s %s %s %s" % (m.group(1), d["slug"], d.get("queue_id"), d["pr_url"]))
PY
)"
  case "$out" in GO*) ;; *) say "post phase: $out (nothing merged)"; return 0;; esac
  set -- $out; pr="$2"; slug="$3"; qid="$4"; prurl="$5"
  if [ "$DRY" = 1 ]; then
    say "post phase: GO PR #$pr ($slug): running the merge step in dry-run"
    python3 -I "$HOME/scripts/blog_merge_and_verify.py" "$pr" --dry-run; rc=$?
  else
    say "post phase: merge step for PR #$pr ($slug)"
    timeout 4500 python3 -I "$HOME/scripts/blog_merge_and_verify.py" "$pr" >> "$LOG" 2>&1; rc=$?
  fi
  case "$rc" in
    0) res=published ;; 5) res="merged, not live" ;; 3|4) res=held ;; 6) res="merge failed" ;; *) res=error ;;
  esac
  case "$rc" in
    0|5)
      if [ "$DRY" = 1 ]; then "$HOME/scripts/run-blog-social-scheduler.sh" --dry-run --no-gate
      else "$HOME/scripts/run-blog-social-scheduler.sh" --no-gate; fi ;;
  esac
  live=""; [ "$rc" = 0 ] && live="https://www.benjis.com/blog/$slug"
  if [ "$DRY" = 1 ]; then say "post phase: exit $rc, would log run=publish result=$res"; return 0; fi
  python3 -I - "$RUNLOG" "$T_DATE" "$qid" "$slug" "$prurl" "$live" "$res" "$rc" <<'PY'
import json, sys
f, date, qid, slug, pr, live, res, rc = sys.argv[1:9]
with open(f, "a") as fh:
    fh.write(json.dumps({"date": date, "run": "publish", "queue_id": qid, "slug": slug, "pr_url": pr,
                         "live_url": live or None, "result": res, "merge_exit": int(rc)}) + "\n")
PY
  say "post phase: logged result=$res"
}

if [ "$DRY" = 1 ]; then
  echo "gate OPEN ($T_DATE $T_HOUR:xx Toronto, Monday, no post in $FROM..$T_DATE): would run claude -p with the SKILL.md body (draft, checks, PR, wait for green CI, merge, confirm live, run the social scheduler; stops before merge only on a hold); claude not started (--dry-run)"
  # dry-run of the phase after claude: BLOG_DRY_RUNLOG=<fixture jsonl> (plus BLOGMERGE_* / SCHED_* fixtures)
  [ -n "${BLOG_DRY_RUNLOG:-}" ] && post_phase "$BLOG_DRY_RUNLOG"
  exit 0
fi

PROMPT="$(awk 'BEGIN{n=0} /^---$/ && n<2 {n++; next} n>=2' "$SKILL")"
{ echo "== $(date -u +%FT%TZ) run"; cd "$HOME/dev/benjis-content-engine" && claude -p "$PROMPT" --dangerously-skip-permissions; echo "== exit $?"; } >> "$LOG" 2>&1
post_phase "$RUNLOG"
