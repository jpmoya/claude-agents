#!/bin/bash
# Weekly blog run for ONE brand profile (fully automated, JP 2026-12-01: draft, checks, PR, green CI, merge, live check,
# social scheduler; no human approval). Cron runs `run-all.sh weekly` at 13:00 and 14:00 UTC every day, which calls this
# once per enabled profile; profile.py guarantees the profile's local cadence hour falls in one of those two UTC hours in
# both DST states. The gate below proceeds only when:
#   - local time in the profile's timezones.cadence is cadence.weekday, hour cadence.hour
#   - this local day has no run logged yet for this brand
#   - no post of this brand was published in the last cadence.min_days_between_posts days (local dates: today-N .. today)
# "Published" = a <site.posts_dir>/*.mdx on origin/main of the profile's site clone whose frontmatter date is within the
# window (future dates ignored), or a "result":"published" line of this brand in the run log (a line with no "brand"
# key belongs to the default brand, content/brands/DEFAULT).
# Flags: --brand <b>  the profile (default: content/brands/DEFAULT).
#        --dry-run  evaluate the gate and print the decision; never starts claude. With BLOG_DRY_RUNLOG=<fixture jsonl>
#        it also runs the merge-and-confirm-live phase that follows claude, in dry-run (no merge, no Buffer write).
#        A disabled profile runs normally in dry-run (first line says cron skips it); without --dry-run it exits 0.
#        BLOG_GATE_NOW="YYYY-MM-DD HH:MM" (cadence local time) overrides the clock; honoured only with --dry-run, or
#        in tests with BLOG_ALLOW_CLOCK_OVERRIDE=1. CLAUDE_BIN overrides the claude CLI (tests).
set -u
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
export TZ=UTC
ENGINE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DRY=0; BRAND=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --brand) BRAND="${2:-}"; shift ;;
    --brand=*) BRAND="${1#--brand=}" ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
PROFILE_SH="$(python3 -I "$ENGINE/profile.py" ${BRAND:+"$BRAND"} --shell)" || exit 2
eval "$PROFILE_SH"

report() { python3 -I "$ENGINE/report_error.py" --route run-blog.sh --brand "$P_BRAND" --message "$1" >/dev/null 2>&1 || true; }

if [ "$P_ENABLED" != 1 ]; then
  if [ "$DRY" = 1 ]; then echo "profile $P_BRAND disabled: cron skips it"; else echo "profile $P_BRAND disabled"; exit 0; fi
fi

LOG="$P_LOGS_DIR/cron.log"; mkdir -p "$(dirname "$LOG")"
SITE="$P_SITE"
RUNLOG="$P_RUNLOG"
CUT="$P_CUT"

if [ -n "${BLOG_GATE_NOW:-}" ] && { [ "$DRY" = 1 ] || [ "${BLOG_ALLOW_CLOCK_OVERRIDE:-}" = 1 ]; }; then
  NOW="$(TZ="$P_CAD_TZ" date -d "$BLOG_GATE_NOW" +%s)" || { echo "bad BLOG_GATE_NOW"; exit 2; }
else
  NOW="$(date +%s)"
fi
tt() { TZ="$P_CAD_TZ" date -d "@$1" "+$2"; }
T_DATE="$(tt "$NOW" %F)"; T_HOUR="$(tt "$NOW" %H)"; T_DOW="$(tt "$NOW" %u)"
FROM="$(tt $((NOW - CUT*86400)) %F)"

say() { if [ "$DRY" = 1 ]; then echo "$*"; else echo "== $(date -u +%FT%TZ) $*" >> "$LOG"; fi; }
closed() { say "gate closed: $1"; exit 0; }

# Insight queue refresh, on every run and before the gate (#insight-queue): the status page's queue is rebuilt from the
# brand's seed file each time the engine runs, so it fills itself after a content refresh instead of depending on a
# hand push. The push replaces only the items; approve/skip decisions and written marks survive it. Not in dry-run.
# Non-fatal: a failed push is reported and the run goes on (the queue keeps its last snapshot).
if [ "$DRY" != 1 ]; then
  if ! "${INSIGHT_PUSH_BIN:-$ENGINE/../../skills/orchestrate/push-insight-queue.sh}" --all-ranked --brand "$P_BRAND" >> "$LOG" 2>&1; then
    report "insight queue push failed (push-insight-queue.sh --all-ranked --brand $P_BRAND)"
  fi
fi

# this brand's lines in the run log: RAN (a daily line today), PUBLISHED (dates of published lines), PUBCOUNT
runlog_facts() {
  [ -f "$RUNLOG" ] || { echo "RAN=0 PUBCOUNT=0 PUBLISHED=''"; return 0; }
  python3 -I - "$RUNLOG" "$T_DATE" "$P_BRAND" "$P_DEFAULT_BRAND" <<'PY'
import json, re, shlex, sys
f, today, brand, default = sys.argv[1:5]
ran, dates = 0, []
for l in open(f, errors="replace"):
    try:
        d = json.loads(l)
    except Exception:
        continue
    if not isinstance(d, dict) or d.get("brand", default) != brand:
        continue
    if d.get("run") == "daily" and d.get("date") == today:
        ran = 1
    if d.get("result") == "published" and re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(d.get("date"))):
        dates.append(d["date"])
print(f"RAN={ran} PUBCOUNT={len(dates)} PUBLISHED={shlex.quote(' '.join(dates))}")
PY
}
eval "$(runlog_facts)"

[ "$T_DOW" = "$P_WEEKDAY" ] || closed "$P_CAD_LABEL day is not $P_WEEKDAY_NAME (dow=$T_DOW, $T_DATE)"
[ "$T_HOUR" = "$P_HOUR" ]   || closed "$P_CAD_LABEL hour is $T_HOUR, not $P_HOUR"
[ "$RAN" = 1 ] && closed "already ran on $T_DATE"

# newest published date in the window
timeout 90 git -C "$SITE" fetch -q origin main 2>/dev/null || say "note: git fetch failed, using local origin/main"
DATES="$(git -C "$SITE" grep -h -E '^date: ' origin/main -- "$P_POSTS_DIR/*.mdx" 2>/dev/null | sed -E 's/^date: *"?([0-9-]{10}).*/\1/' | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')" \
  || true
[ -n "$DATES" ] || closed "cannot read blog post dates from origin/main (fail closed)"
[ -n "$PUBLISHED" ] && DATES="$(printf '%s\n%s\n' "$DATES" "$(printf '%s\n' $PUBLISHED)")"
RECENT="$(printf '%s\n' "$DATES" | awk -v f="$FROM" -v t="$T_DATE" 'NF && $0>=f && $0<=t' | sort | tail -1)"
[ -z "$RECENT" ] || closed "a post was published on $RECENT (window $FROM..$T_DATE)"

# Post-Claude phase (runs in this wrapper, not in the claude -p call, which cannot wait out CI): merge when this brand's
# daily line says pr_opened with no holds, confirm live, run the social scheduler, log a "run":"publish" line.
# held_review_posts: N holds the brand's first N posts (fewer than N published lines): nothing merged, a held line logged.
post_phase() {
  local plog="$1" out rc pr slug qid prurl res live hold
  out="$(python3 -I - "$plog" "$T_DATE" "$P_BRAND" "$P_DEFAULT_BRAND" <<'PY'
import json, re, sys
rows = []
for l in open(sys.argv[1]):
    try: d = json.loads(l)
    except Exception: continue
    if not isinstance(d, dict) or d.get("brand", sys.argv[4]) != sys.argv[3]: continue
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
  if [ "$PUBCOUNT" -lt "$P_HELD_REVIEW" ]; then
    hold="first $P_HELD_REVIEW posts held for JP review"
    say "post phase: SKIP $hold (nothing merged)"
    [ "$DRY" = 1 ] && return 0
    write_line "$qid" "$slug" "$prurl" "" held "" "$hold"
    say "post phase: logged result=held"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    say "post phase: GO PR #$pr ($slug): running the merge step in dry-run"
    python3 -I "$ENGINE/blog_merge_and_verify.py" "$pr" --brand "$P_BRAND" --dry-run; rc=$?
  else
    say "post phase: merge step for PR #$pr ($slug)"
    timeout 4500 python3 -I "$ENGINE/blog_merge_and_verify.py" "$pr" --brand "$P_BRAND" >> "$LOG" 2>&1; rc=$?
  fi
  case "$rc" in
    0) res=published ;; 5) res="merged, not live" ;; 3|4) res=held ;; 6) res="merge failed" ;; *) res=error ;;
  esac
  case "$rc" in
    0|5)
      if [ "$DRY" = 1 ]; then "$ENGINE/run-social.sh" --brand "$P_BRAND" --dry-run --no-gate
      else "$ENGINE/run-social.sh" --brand "$P_BRAND" --no-gate; fi ;;
  esac
  live=""; [ "$rc" = 0 ] && live="$P_BLOG_URL/$slug"
  if [ "$DRY" = 1 ]; then say "post phase: exit $rc, would log run=publish result=$res"; return 0; fi
  case "$rc" in 0|3|4) ;; *) report "merge step for PR #$pr ($slug) exited $rc: $res" ;; esac
  write_line "$qid" "$slug" "$prurl" "$live" "$res" "$rc" ""
  say "post phase: logged result=$res"
}

write_line() {  # <queue_id> <slug> <pr_url> <live_url> <result> <merge_exit> <hold>
  mkdir -p "$(dirname "$RUNLOG")"
  python3 -I - "$RUNLOG" "$T_DATE" "$P_BRAND" "$@" <<'PY'
import json, sys
f, date, brand, qid, slug, pr, live, res, rc, hold = sys.argv[1:11]
row = {"date": date, "brand": brand, "run": "publish", "queue_id": qid, "slug": slug, "pr_url": pr,
       "live_url": live or None, "result": res, "merge_exit": int(rc) if rc else None}
if hold:
    row["holds"] = [hold]
with open(f, "a") as fh:
    fh.write(json.dumps(row) + "\n")
PY
}

if [ "$DRY" = 1 ]; then
  echo "gate OPEN ($T_DATE $T_HOUR:xx $P_CAD_LABEL, $P_WEEKDAY_NAME, no post in $FROM..$T_DATE): would run claude -p with the SKILL.md body (draft, checks, PR, wait for green CI, merge, confirm live, run the social scheduler; stops before merge only on a hold); claude not started (--dry-run)"
  # dry-run of the phase after claude: BLOG_DRY_RUNLOG=<fixture jsonl> (plus BLOGMERGE_* / SCHED_* fixtures)
  [ -n "${BLOG_DRY_RUNLOG:-}" ] && post_phase "$BLOG_DRY_RUNLOG"
  exit 0
fi

PROMPT="$(python3 -I "$ENGINE/profile.py" "$P_BRAND" --render "$ENGINE/prompts/weekly-run.md")" \
  || { say "prompt render failed, claude not started"; report "prompt render failed"; exit 1; }
mkdir -p "$(dirname "$RUNLOG")"
{ echo "== $(date -u +%FT%TZ) run ($P_BRAND, writer $P_WRITER)"; cd "$P_ENGINE_DIR" && "${CLAUDE_BIN:-claude}" -p "$PROMPT" --dangerously-skip-permissions; CRC=$?; echo "== exit $CRC"; } >> "$LOG" 2>&1
[ "${CRC:-1}" = 0 ] || report "claude -p weekly run exited ${CRC:-1} (cd $P_ENGINE_DIR)"
eval "$(runlog_facts)"
post_phase "$RUNLOG"
