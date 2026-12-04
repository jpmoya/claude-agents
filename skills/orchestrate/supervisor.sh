#!/bin/bash
# Stateless supervisor tick — cron runs it every 2 min (VM even minutes, Mac odd minutes). One tick does, in order:
#   0a. goal step (#195, moved first in #796): registry sync + goal keep-alive, right after the since-sync, before any slow stage
#   0b. worktree sweep (time-gated to once per 30 min; a bounded background job since #796): remove merged, clean-enough ad hoc worktrees under DISPATCH_REPOS
#   Timing and budget (#796): `[tick-timing] stage=<n> secs=<s>` for stages over 5 s and a total line; TICK_BUDGET_SECS (soft, skips only label
#   reconcile and the stale digest) and TICK_HARD_SECS (hard, stops the tick cleanly) in config.sh
#   1. restart exited non-terminal local orchestrators with backoff; 1b: requeue held runs whose machine-clearable cause
#      (CI, merge conflict, dependency, start-gate #677) has cleared, remind JP once of a run waiting on him (#677)
#   2. drain the local launch queue (up to DRAIN_MAX_PER_TICK launches, slots and memory re-checked before each)
#   3. label lifecycle: drop agent-in-progress on issues this machine finished, parked, or abandoned
#   4. label reconciliation: clear orphaned agent-in-progress labels (no local pid, no queue, stale marker)
#   3b. intake: triage one user-feedback-intake issue from DISPATCH_REPOS (claim, swap label, launch `--agent intake`)
#   3c. spec: PM-only spec run for one `user-feedback-needs-spec` idea from DISPATCH_REPOS (no agent-go, no orchestrator; ends in agent-proposed)
#   5. shared dispatch: launch one agent-go issue from DISPATCH_REPOS after winning a claim
#   3d. goal step (#195): keep-alive, pacing, parking, completion of goal-bound delivery leads pinned to this host
#   7. status reconcile: refresh listed tickets from GitHub (backgrounded, throttled to once per 600 s; issue #51)
#   8. PM Slack DM poll: record JP's replies to delivery-lead asks (backgrounded, no-op without PM_SLACK_BOT_TOKEN; issue #117)
#   9. stale-work digest: log (never act on) stale agent-go, stuck ci_red/ci_pending/merge_conflict holds, disk
#      pressure >= 85%, feedback tickets with no owner (#676) (throttled to once per 600 s; issue #491)
# One launch per tick max outside the drain (step 2 may start up to DRAIN_MAX_PER_TICK queued runs). All state is local (~/.claude/pipeline/state); the only shared state is the issue's markers and labels.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/config.sh"
# shared launcher helpers: SETSID probe, capacity checks, marker jq expression (issue #8)
source "$HERE/pipeline-lib.sh"
# shared run-state derivation + report_status_async (issue #10)
source "$HERE/run-state.sh"
# goal-bound delivery lead library (goal-lib.sh; the goal step #195 lives there)
source "$HERE/goal-lib.sh"
source "$HERE/gh-scope.sh"   # gh_scope_check: the host token lost a required scope -> one alert per outage (2026-11-23 project scope)
# routing-marker vocabulary (marker_re), shared with the handoff hook and the orchestrator
source "$HERE/../../hooks/pipeline-markers.sh" 2>/dev/null || source "$HOME/.claude/hooks/pipeline-markers.sh"

SLOG="$LOGDIR/supervisor.log"
HOST=$(hostname -s)
mkdir -p "$PIPE" "$QUEUE" "$LOGDIR"

# queue_write <file> <issue> <repo> <extra> <not_before> — write to <file>.tmp then mv; never leaves a 0-byte/partial entry (#539)
queue_write() {
  local f=$1
  python3 - "$f.tmp" "$2" "$3" "$4" "$(date -u +%FT%TZ)" "$5" "${6:-auto-restart}" <<'PY' 2>/dev/null && mv "$f.tmp" "$f" 2>/dev/null && return 0
import json, sys
path, issue, repo, extra, qa, nb, reason = sys.argv[1:8]
with open(path, 'w') as fh:
    json.dump({'issue': issue, 'repo': repo, 'extra': extra, 'reason': reason, 'queued_at': qa, 'not_before': int(nb)}, fh)
PY
  rm -f "$f.tmp"
  return 1
}
slog() { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*" >> "$SLOG"; }
# --- Tick timing and wall budget (#796) ------------------------------------------------------------------------------------
# bash's $SECONDS clock only: no `date` fork and no GitHub call per stage. tick_mark <stage> closes a stage and logs it when it
# took more than 5 s; the total line is written by the EXIT handler (_tick_exit) on every exit path of a tick that got the lock.
_TT_LAST=$SECONDS; _TT_STAGE=start
tick_mark() { local d=$(( SECONDS - _TT_LAST )); _TT_LAST=$SECONDS; _TT_STAGE=$1; [ "$d" -gt 5 ] && slog "[tick-timing] stage=$1 secs=$d"; return 0; }
# Soft budget: tick_soft_over <stage> succeeds (and logs once per stage) when the tick is past TICK_BUDGET_SECS, so the caller skips
# that optional stage. Only housekeeping stages ask; restart, drain and dispatch never do.
tick_soft_over() {
  [ "${TICK_BUDGET_SECS:-0}" -gt 0 ] && [ "$SECONDS" -ge "$TICK_BUDGET_SECS" ] || return 1
  slog "[tick-watchdog] soft budget ${TICK_BUDGET_SECS}s passed at ${SECONDS}s (last stage: $_TT_STAGE): skipping $1 this tick"
  return 0
}
# Hard budget: a background watcher (own copy of this function, fd 9 closed by the caller) signals the tick with USR1 once it is
# TICK_HARD_SECS old; _tick_hard_stop logs and exits 0 so the EXIT handler releases the lock. Bash runs the handler between
# commands, so a hung foreground command is ended by the watcher (see below) for the handler to run.
_tick_descendants() {  # <pid> <skip pid> <skip pid> — every process below <pid>, except the two skipped ones and what runs under them
  local k
  for k in $(pgrep -P "$1" 2>/dev/null); do
    { [ "$k" = "$2" ] || [ "$k" = "$3" ]; } && continue
    printf '%s\n' "$k"; _tick_descendants "$k" "$2" "$3"
  done
}
# Only the tick's own short-lived foreground tools are ever ended by the hard stop: gh, git, curl, jq, python3, sleep (and the test stubs'
# `nap`), found by argv[0] or, for a script run through its interpreter, argv[1]. Agent and orchestrator runs (claude, bash -c wrappers, caffeinate)
# are never on the list, and are launched detached anyway.
_tick_is_hung_tool() {  # <pid>
  local c; c=$(ps -o command= -p "$1" 2>/dev/null) || return 1
  set -- $c
  case "${1##*/}" in gh|git|curl|jq|python3|sleep|nap) return 0 ;; esac
  case "${1##*/}" in bash|sh|env|zsh) case "${2##*/}" in gh|git|curl|jq|nap) return 0 ;; esac ;; esac
  return 1
}
tick_hard_watchdog() {  # <tick pid>
  trap - EXIT USR1
  local pid=$1 start=$SECONDS
  while kill -0 "$pid" 2>/dev/null; do
    if [ $(( SECONDS - start )) -ge "$TICK_HARD_SECS" ]; then
      slog "[tick-watchdog] hard budget ${TICK_HARD_SECS}s passed: stopping tick pid=$pid"
      kill -USR1 "$pid" 2>/dev/null
      # bash runs the USR1 handler only between commands: a foreground command that is hung (a gh call) must be ended for the handler to run.
      # Only the tick's own hung tool processes are ended (allow-list below); agent runs are never on it and are launched detached. The
      # background worktree sweep has its own lock and time budget, so its pid (recorded in its lock dir) and what runs under it are skipped.
      sleep 3
      if kill -0 "$pid" 2>/dev/null; then
        local sweep c me; sweep=$(cat "$PIPE/worktree-sweep.lockdir/pid" 2>/dev/null); me=$(sh -c 'echo $PPID')   # me = this watcher (no $BASHPID on bash 3.2)
        # the tick's hung tool processes (see _tick_is_hung_tool), at any depth under it: the command-substitution subshell around a hung gh
        # then returns, and the tick can run its stop handler. The leaf must die too, or it would keep the lock fd open.
        for c in $(_tick_descendants "$pid" "$sweep" "$me"); do _tick_is_hung_tool "$c" && kill -TERM "$c" 2>/dev/null; done
      fi
      return 0
    fi
    sleep 1
  done
}
_tick_hard_stop() { slog "[tick-watchdog] tick stopped at ${SECONDS}s during stage after: $_TT_STAGE; the next tick starts clean"; exit 0; }
# The single EXIT handler of a tick: total line, then the code-sync fast-forward (which also drops the Mac lock dir) when enabled.
_tick_exit() {
  local rc=$?
  slog "[tick-timing] stage=total secs=$SECONDS"
  if type _cs_exit >/dev/null 2>&1; then _cs_exit; elif [ -n "${LOCKDIR:-}" ]; then rmdir "$LOCKDIR" 2>/dev/null; fi
  return $rc
}
# #341: every .held creation logs its path and caller (log line only, no behaviour change)
# #677: a new hold never inherits an earlier hold's start-gate file (step 1 writes a fresh one right after, when it applies)
touch_held() { touch "$1"; rm -f "${1%.held}.startgate"; slog "[held-touch] path=$1 caller=${FUNCNAME[1]:-main}:${BASH_LINENO[0]}"; }
# #632: config.sh dropped these direct-route repos from both repo lists at load (a host config that still names one is
# harmless; every step that walks the repo lists sees the filtered arrays). One line per drop so the stale entry gets cleaned up.
# #882: run state left on disk from before a repo went direct-route is not in those lists: step 1 skips such a dead run, the
# step-1b held loop skips such a held run and do_launch (the single launch funnel) refuses one, so no queue, restart or resume
# path can start it.
while read -r dr_list dr_repo; do [ -n "$dr_repo" ] && slog "[config] dropped direct-route repo $dr_repo from $dr_list"; done <<< "${DIRECT_ROUTE_DROPPED:-}"
# A GitHub rename must never silently blind the scan: resolve canonical names, WARN loudly on rename/unresolvable.
canonicalize_repo_lists

# Event push: every tick, deliberately outside the single-flight lock below — this is the
# keep-alive + safety net (design #10 §4.4), so it must still fire even on a tick that skips
# because a previous one is still running.
report_status_async "tick"

# Status page auto-deploy (#778): on the one host with STATUS_PAGE_DEPLOY_ENABLED=1, deploy status-page/ when its tree on origin/main changed.
# Backgrounded and outside the tick's lock like the push above (9>&- so it never holds the tick lock); it makes no `gh` call (a git fetch only),
# throttles itself, never fails the tick, and is a no-op without wrangler or a Cloudflare credential.
[ "${STATUS_PAGE_DEPLOY_ENABLED:-0}" = 1 ] && ( "$HERE/status-page-deploy.sh" >/dev/null 2>&1 & ) 9>&-

# Pending PRs tab: on the one host with PENDING_PRS_PUSH_ENABLED=1, push the open PRs of the scripts/ci-metrics.repos repos to the status page
# (GET /prs). Same shape as the deploy above: backgrounded, outside the lock, 9>&-; it throttles itself (one push per 3 h, one `gh pr list` per
# repo per push) and never fails the tick.
[ "${PENDING_PRS_PUSH_ENABLED:-0}" = 1 ] && ( "$HERE/push-pending-prs.sh" >/dev/null 2>&1 & ) 9>&-

# Orphan backstop (#897): end the trees a pipeline stage left under PID 1 (or the user's systemd) that stage-run.sh's own
# end-of-stage cleanup cannot reach (a stage killed with SIGKILL, runs not started through stage-run.sh, an orphan of a still-running
# stage): any such tree once its session is over, a test/build runner tree once ORPHAN_REAP_MIN_AGE old or its worktree deleted.
# Only trees with PIPELINE_AGENT in their env and no claude process in them (rules in hooks/proc-reap.py); the rest is listed in
# $LOGDIR/orphans-left.txt. orphan_sweep (pipeline-lib.sh) posts one Slack line when it ended something and alerts when it failed.
# Same shape as above: backgrounded, outside the lock, 9>&-, never fails the tick.
[ "${ORPHAN_REAP_ENABLED:-1}" = 1 ] && ( orphan_sweep & ) 9>&-

# Scheduled app workflows (#769) are not fired from the tick (#783): they have their own 1-minute cron job (installed by install.sh),
# because a tick takes 6-60 minutes and the release router must fire every 5.

# Acquire lock — exit if previous tick still running
if command -v flock >/dev/null 2>&1; then
  exec 9>"$PIPE/supervisor.lock"
  flock -n 9 || exit 0
else
  # macOS has no flock: mkdir is atomic; a lock older than the limit below is a dead tick, reclaim it
  LOCKDIR="$PIPE/supervisor.lockdir"
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    # a lock older than max(10 min, hard tick budget + 2 min) is a dead tick (#796: a live tick is stopped by TICK_HARD_SECS, so it is never older)
    _lock_min=$(( ${TICK_HARD_SECS:-0} / 60 + 2 )); [ "$_lock_min" -ge 10 ] || _lock_min=10
    if [ -n "$(find "$LOCKDIR" -maxdepth 0 -mmin +"$_lock_min" 2>/dev/null)" ]; then rmdir "$LOCKDIR" 2>/dev/null; mkdir "$LOCKDIR" 2>/dev/null || exit 0
    else exit 0; fi
  fi
fi
# One EXIT handler for the whole tick (#796): total timing line, then the Mac lock dir drop and the code-sync fast-forward below.
trap _tick_exit EXIT
trap _tick_hard_stop USR1
# Hard wall budget (#796): the watcher is backgrounded with fd 9 closed so it never holds the tick lock.
if [ "${TICK_HARD_SECS:-0}" -gt 0 ]; then tick_hard_watchdog "$$" >/dev/null 2>&1 9>&- & fi

# Code sync (docs/host-sync.md), inside the lock: refuse to launch on code that cannot be brought current; otherwise
# the EXIT trap fast-forwards main after this script has finished reading itself (the next tick runs the new code).
# A refusal is never silent (16 h VM outage, 472 unseen refusals): every stale tick and every failed fast-forward
# raises code_sync_alert ($PIPE/code-sync.alert, shown by `launcher.sh status`, + throttled Slack); the guard
# reopening clears it.
CS_STATE=fresh
if [ "${CODE_SYNC_ENABLED:-1}" = 1 ]; then
  source "$HERE/code-sync.sh"
  CS_STATE=$(code_sync_state 2>>"$SLOG")
  _cs_exit() {
    [ -n "${LOCKDIR:-}" ] && rmdir "$LOCKDIR" 2>/dev/null
    [ "$CS_STATE" = fixable ] || return 0
    if code_sync_apply 2>>"$SLOG"; then
      slog "[code-sync] fast-forwarded to $(git -C "$HERE" rev-parse --short HEAD)"; code_sync_clear_alert
    else
      slog "[code-sync] APPLY FAILED: could not fast-forward to origin/main (git's reason is the line above); this host keeps running old code until it is fixed"
      code_sync_alert apply_failed "fast-forward to origin/main failed, host still on $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null)"
    fi
  }
  if [ "$CS_STATE" = stale ]; then
    CS_WHY=$(code_sync_why 2>/dev/null); CS_TAB=$(printf '\t')
    slog "[code-sync] STALE: checkout is behind origin/main or off main and cannot be fixed safely; refusing to launch this tick. Reason: ${CS_WHY#*$CS_TAB}"
    code_sync_alert "${CS_WHY%%$CS_TAB*}" "${CS_WHY#*$CS_TAB}"
    exit 0
  fi
  [ "$CS_STATE" = fresh ] && code_sync_clear_alert
fi

to_epoch() {  # ISO-8601 UTC → epoch; portable (macOS date has no -d)
  python3 -c "import sys,datetime; print(int(datetime.datetime.strptime(sys.argv[1],'%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=datetime.timezone.utc).timestamp()))" "$1" 2>/dev/null || echo 0
}

power_ok() {  # Mac: dispatch new work only on AC power (a sleeping laptop strands claimed issues). Linux: always.
  [ "$(uname)" = "Darwin" ] || return 0
  [ "${ALLOW_BATTERY:-0}" = "1" ] && return 0   # machine-local opt-out (config.local.sh); the Mac must be kept awake
  local batt pct
  batt=$(pmset -g batt 2>/dev/null)
  printf '%s' "$batt" | grep -q "AC Power" && return 0
  # On battery: dispatch while charge >= BATTERY_MIN_PCT (default 30; 0 = never on battery). keep_awake holds the machine awake, so the
  # old "a sleeping laptop strands claimed issues" reason no longer applies above the floor (20.3 h of dispatch lost 10-14..10-16).
  pct=$(printf '%s' "$batt" | grep -oE '[0-9]+%' | head -1 | tr -d '%')
  [ -n "$pct" ] && [ "${BATTERY_MIN_PCT:-30}" -gt 0 ] && [ "$pct" -ge "${BATTERY_MIN_PCT:-30}" ]
}

# keep_awake — Mac only: every tick (launchd, every 2 min) holds an idle-sleep assertion for 5 min while any orchestrator/goal/queued run
# exists, so ticks overlap and the lid-open Mac never idles to sleep mid-run. No-op on Linux or when caffeinate is missing.
keep_awake() {
  [ "$(uname)" = "Darwin" ] || return 0
  [ "${KEEP_AWAKE:-1}" = "1" ] || return 0
  command -v caffeinate >/dev/null 2>&1 || return 0
  local f busy=0
  ls "$QUEUE"/orch-*.json >/dev/null 2>&1 && busy=1
  for f in "$PIPE"/orch-*.pid "$PIPE"/goal-*.pid; do
    [ -f "$f" ] && kill -0 "$(cat "$f" 2>/dev/null)" 2>/dev/null && busy=1
  done
  [ "$busy" -eq 1 ] || return 0
  # 9>&-: caffeinate outlives the tick; with the lock fd inherited it kept the lock 300 s and later ticks exited silently (#603)
  nohup caffeinate -i -t 300 >/dev/null 2>&1 9>&- &
  slog "[keep-awake] caffeinate -i -t 300 (pid $!)"
}

# gh_err_line <stderr file> — gh's error as ONE line for logs: first line, tokens/Bearer redacted, trimmed to 200 chars (#388).
gh_err_line() {
  head -1 "$1" 2>/dev/null | sed -E -e 's/(gh[pousr]_|github_pat_)[A-Za-z0-9_]+/[redacted]/g' -e 's/([Bb]earer|[Tt]oken)[ =:]+[^ ]+/\1 [redacted]/g' -e 's/token=\[redacted\]|token=[^ ]+/token=[redacted]/g' | cut -c1-200
}

autoretry_alert() {  # <issue> <what> [step, default auto-retry] — Slack webhook, tags only (release = commit SHA); never command output
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  local rel msg step=${3:-auto-retry}
  rel=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --short HEAD 2>/dev/null || echo unknown)
  local ref="#$1"; case "$1" in ''|*[!0-9]*) ref="$1" ;; esac   # a non-numeric first arg is a label, not an issue (#624)
  msg="supervisor read failed for $ref ($2): release=$rel environment=$(hostname -s 2>/dev/null || echo unknown) route=supervisor/$step"
  curl -s --max-time 10 -X POST -H 'Content-type: application/json' \
    --data "$(jq -nc --arg t "$msg" '{text:$t}')" "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 || true
}

# issue_info_rest <checkout> <issue> → JSON {state, body, comments:[{id,body,createdAt}]} over REST (the old `gh issue view --json
# state,body,comments` shape, #388). On failure returns 1 and prints a one-line, token-free reason instead.
issue_info_rest() {
  local repo=$1 issue=$2 slug errf iss com rc=0
  ! type repo_dir_current >/dev/null 2>&1 || repo=$(repo_dir_current "$repo")   # #792: a state file written before the rename names the old checkout directory
  slug=$(repo_slug "$repo"); errf=$(mktemp "${TMPDIR:-/tmp}/iir-err.XXXXXX")
  if [ -z "$slug" ]; then rm -f "$errf"; echo "rc=1: repo name not resolvable"; return 1; fi
  iss=$({ cd "$repo" 2>/dev/null || true; } && gh api "repos/$slug/issues/$issue" 2>"$errf" </dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    com=$({ cd "$repo" 2>/dev/null || true; } && gh api "repos/$slug/issues/$issue/comments?per_page=100" --paginate 2>>"$errf" </dev/null) || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$com" | jq -s '{c: (map(if type == "array" then .[] else . end))}' 2>>"$errf" | jq -c --argjson i "$iss" \
      '{state: (($i.state // "") | ascii_upcase), body: ($i.body // ""), updatedAt: $i.updated_at,
        author: (if ($i.user.login | type) == "string" then {login: $i.user.login} else null end),
        comments: [.c[] | {id: .id, body: .body, createdAt: .created_at, author: (if (.user.login | type) == "string" then {login: .user.login} else null end)}]}' 2>>"$errf" \
      && { rm -f "$errf"; return 0; }
    rc=1
  fi
  echo "rc=$rc: $(gh_err_line "$errf")"; rm -f "$errf"; return 1   # stdout = the reason on failure
}

latest_marker() {  # the GATE marker: newest real routing marker whose agent is not delivery-lead (or its legacy alias project-manager) (NOTEs and off-vocabulary lines are inert).
  # Parallel pairs (claude-agents#169, replaces the #133 exception): except for stages dispatched in parallel from the same marker (ui-ux-designer ∥ solutions-architect, fullstack-developer ∥ test-reviewer, code-reviewer ∥ test-reviewer): when that latest marker is not itself a `BLOCKED` / `TEST DEFECT` / `FAIL` and the nearest earlier marker from a different stage is a `BLOCKED`, `TEST DEFECT` or `FAIL` from its parallel partner, that earlier marker is the gate marker and stays so until its own stage posts again. A sibling's later marker answers the sibling's work, not the blocked stage. For fullstack-developer ∥ test-reviewer the partner block is `BLOCKED` / `TEST DEFECT` / `TESTS FAIL` only (a bare `FAIL` is the narrow review after the developer's fix, not a partner), and a developer `IMPLEMENTED` also stays the gate marker over a later `TESTS APPROVED`.
  # When the newest routing marker overall is a `[delivery-lead]` (or legacy `[project-manager]`) one (it follows the gate marker), it is printed on a 2nd line.
  # Both come out of the same single paginated REST comments read (claude-agents#59, #388).
  local repo=$1 issue=$2 pre=${3:-} pre_author=${4:-} last list prog
  last=$(marker_last_jq); list=${last% | last // \"none\"}   # list = the same expression minus its final `last`
  prog="($last) as \$last | {author: .author, comments: [.comments[] | select(.body | test(\"^\\\\*\\\\*\\\\[(delivery-lead|project-manager)\\\\] \") | not)]} as \$np  # legacy alias
    | (\$np | $last) as \$g0 | (\$np | $list) as \$m | (\$m | length) as \$n
    | ((\$g0 | capture(\"^\\\\*\\\\*\\\\[(?<a>[a-z-]+)\\\\]\")? // {a: \"\"}).a) as \$ga
    | ([\$m[0:(\$n - 1)] | reverse[] | select(((capture(\"^\\\\*\\\\*\\\\[(?<a>[a-z-]+)\\\\]\")? // {a: \"\"}).a) != \$ga)] | first // null) as \$p
    | (if \$p == null then \"\" else ((\$p | capture(\"^\\\\*\\\\*\\\\[(?<a>[a-z-]+)\\\\]\")? // {a: \"\"}).a) end) as \$pa
    | ([\$pa, \$ga] | sort) as \$pair
    | (if (\$g0 | test(\"\\\\] (BLOCKED|TEST DEFECT|FAIL|TESTS FAIL)\") | not) and \$p != null and (if \$pair == [\"fullstack-developer\", \"test-reviewer\"] then ((\$p | test(\"\\\\] (BLOCKED|TEST DEFECT|TESTS FAIL)\")) or ((\$p | test(\"\\\\] IMPLEMENTED\")) and (\$g0 | test(\"\\\\] TESTS APPROVED\")))) else (\$p | test(\"\\\\] (BLOCKED|TEST DEFECT|FAIL|TESTS FAIL)\")) end)
         and (\$pair == [\"solutions-architect\", \"ui-ux-designer\"] or \$pair == [\"fullstack-developer\", \"test-reviewer\"] or \$pair == [\"code-reviewer\", \"test-reviewer\"])
       then \$p else \$g0 end) as \$g1
    | (if (\$g1 | test(\"^\\\\*\\\\*\\\\[jp\\\\] SKIP MOCKUPS\\\\*\\\\*\")) then ([\$m[] | select(test(\"\\\\] (DEPLOYED|DEPLOYED TO STAGING|APPLIED|SPLIT)(\\\\*\\\\*)?\$\"))] | last // \$g1) else \$g1 end) as \$gate  # a SKIP MOCKUPS after a terminal marker is inert (#551)
    | if (\$last | test(\"^\\\\*\\\\*\\\\[(delivery-lead|project-manager)\\\\] \") | not) then \$gate else \$gate + \"\\n\" + \$last end  # legacy alias"
  # REST, not GraphQL (#388): the shared GraphQL budget runs out hourly; the REST core limit is separate (same shape as #57's hook).
  # A failed read is "?" — callers must treat it as unknown, never as "no progress" (#387) — and is logged with rc + gh's first error line.
  # One comments call per read; the issue author (SKIP MOCKUPS check, #272) is fetched only when such a comment exists.
  local slug errf raw out rc=0 author=""
  ! type repo_dir_current >/dev/null 2>&1 || repo=$(repo_dir_current "$repo")   # #792: old checkout directory name from a pre-rename state file
  slug=$(repo_slug "$repo"); errf=$(mktemp "${TMPDIR:-/tmp}/lm-err.XXXXXX")
  if [ -n "$pre" ]; then   # #548: the caller already fetched the comments (one merged JSON array): no gh call
    raw=$pre; author=$pre_author
  elif [ -z "$slug" ]; then rc=1; echo "repo name not resolvable" > "$errf"
  else raw=$({ cd "$repo" 2>/dev/null || true; } && gh api "repos/$slug/issues/$issue/comments?per_page=100" --paginate 2>"$errf" </dev/null) || rc=$?; fi
  if [ "$rc" -eq 0 ]; then
    raw=$(printf '%s' "$raw" | jq -s '{comments: (map(if type == "array" then .[] else . end))}' 2>>"$errf") || rc=1
  fi
  if [ "$rc" -eq 0 ] && printf '%s' "$raw" | grep -qE 'SKIP MOCKUPS|\[jp\] (MOCKUPS APPROVED|GO)'; then
    [ -n "$author" ] || author=$({ cd "$repo" 2>/dev/null || true; } && gh api "repos/$slug/issues/$issue" 2>/dev/null </dev/null | jq -r '.user.login // empty' 2>/dev/null) || author=""   # failure => no author => the skip is ignored, the gate stays
    [ -z "$author" ] || raw=$(printf '%s' "$raw" | jq -c --arg a "$author" '. + {author: {login: $a}}')
  fi
  if [ "$rc" -eq 0 ] && out=$(printf '%s' "$raw" | jq -r "$prog" 2>>"$errf") && [ -n "$out" ]; then
    rm -f "$errf"; printf '%s\n' "$out"; return 0
  fi
  [ "$rc" -ne 0 ] || rc=1
  slog "[marker] ${slug:-$repo}#$issue — marker read failed rc=$rc: $(gh_err_line "$errf")"
  rm -f "$errf"
  autoretry_alert "$issue" "latest_marker" latest_marker
  echo "?"
}

# blocked_class_of <issue json with .comments> → the `Blocked on: <class>` word of the latest routing marker when it is a
# BLOCKED, else empty. One rule for the step-1 gate alert wording (#271) and the auto-retry scan (#250).
blocked_class_of() {
  printf '%s' "$1" | jq -r --arg re "$(marker_re)" '
    ([(.comments // [])[] | select(.body | split("\n")[0] | test($re))] | last) as $g
    | if $g == null or ($g.body | split("\n")[0] | test("\\] BLOCKED(\\*\\*|:| |$)") | not) then empty
      else (($g.body | split("\n")[1] // "") | capture("^Blocked on: (?<w>[a-z_]+)( |$)") | .w) // empty end' 2>/dev/null
}

# blocked_marker_of <issue json with .comments> → first line of the latest BLOCKED routing marker, or empty.
# #484: lets the 1b auto-retry loop write the same "waiting on JP — <marker>; relaunch..." alert text as the #271
# gate branch, for a ci_pending/ci_red hold that ci_infra_gate classifies as a real (never-clearing) failure.
blocked_marker_of() {
  printf '%s' "$1" | jq -r --arg re "$(marker_re)" '
    ([(.comments // [])[] | select(.body | split("\n")[0] | test($re))] | last) as $g
    | if $g == null or ($g.body | split("\n")[0] | test("\\] BLOCKED(\\*\\*|:| |$)") | not) then empty
      else ($g.body | split("\n")[0]) end' 2>/dev/null
}

issue_is_closed() {
  local repo=$1 issue=$2
  local state
  state=$(cd "$repo" 2>/dev/null && gh issue view "$issue" --json state --jq .state 2>/dev/null) || return 1
  [ "$state" = "CLOSED" ]
}

# --- Stale-work digest (#491) -------------------------------------------------------------------
# Pure observability: never mutates GitHub or local state. Logged via slog (route=supervisor-tick)
# and, on an error while computing a finding, one Slack alert per digest run reusing the existing
# webhook. Throttled like reconcile-status.sh's own throttle (a stamp file + the same _rs_mtime
# helper), so it runs at most once per STALE_DIGEST_INTERVAL_SECS, not on every 2-minute tick.
STALE_DIGEST_INTERVAL_SECS=600

# sw_alert <what> — at most one Slack alert per digest run, however many lookups fail ($SW_ALERTED
# gates it); same tags-only shape as autoretry_alert (release = commit SHA, environment = host).
SW_ALERTED=0
sw_alert() {
  [ "$SW_ALERTED" -eq 0 ] || return 0
  SW_ALERTED=1
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  local rel msg
  rel=$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)
  msg="stale-work digest error: $1: release=$rel environment=$(hostname -s 2>/dev/null || echo unknown) route=supervisor-tick"
  curl -s --max-time 10 -X POST -H 'Content-type: application/json' \
    --data "$(jq -nc --arg t "$msg" '{text:$t}')" "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 || true
}

# sw_marker_ts <owner/repo> <issue> → epoch of the newest routing-marker comment, or empty (read failure
# or none found). Same raw-fetch + jq -s normalize shape as latest_marker() above, read-only.
sw_marker_ts() {
  local owner_repo=$1 issue=$2 raw ts
  raw=$(gh api "repos/$owner_repo/issues/$issue/comments?per_page=100" --paginate 2>/dev/null </dev/null) || return 1
  ts=$(printf '%s' "$raw" | jq -s '{comments: (map(if type == "array" then .[] else . end))}' 2>/dev/null \
    | jq -r --arg re "$(marker_re)" '[.comments[] | select(.body | split("\n")[0] | test($re))] | last.created_at // empty' 2>/dev/null) || return 1
  [ -n "$ts" ] || return 1
  printf '%s\n' "$ts"
}

# sw_registry_cache / sw_load_registry — the goal registry (_goal_registry_json) read at most once per digest run.
SW_REGISTRY_LOADED=0
SW_REGISTRY_JSON=""
sw_load_registry() {
  [ "$SW_REGISTRY_LOADED" -eq 1 ] && return 0
  SW_REGISTRY_LOADED=1
  SW_REGISTRY_JSON=$(_goal_registry_json 2>/dev/null) || SW_REGISTRY_JSON=""
}

# sw_covered <owner/repo> <milestone number, or empty> <labels as a JSON array> → 0 covered by an approved
# (go:true) goal, 1 not covered, 2 unknown (a read failed; the caller must not report the ticket as stale).
# Milestone goals: the same rules as goal_milestone_approved, answered from SW_REGISTRY_JSON (#548). Label goals: the registry's
# open go:true label-goal entries (goal-lib's "label:<name>" spec) matched against the ticket's own labels
# ("goal-label matching" — never this host's live/queued state, which only knows about goals running here).
sw_covered() {
  local owner_repo=$1 ms=$2 labels=$3
  sw_load_registry
  [ -n "$SW_REGISTRY_JSON" ] || return 2   # unreadable: fail closed
  if [ -n "$ms" ] && [ "$ms" != null ]; then
    # #548: the same rules as goal_milestone_approved, answered from the registry already loaded for this run
    printf '%s' "$SW_REGISTRY_JSON" | jq -e --arg repo "$owner_repo" --arg ms "$ms" \
      'def covers: .spec == "\($repo):milestone:\($ms)" or .spec == "\($repo):milestones:all"
                  or ((.spec | startswith("\($repo):milestone:")) and (.id | endswith("-ms-\($ms)")));
       any(.[]; .state == "open" and .st != "unreadable" and covers and ((.block.go // false) == true))' >/dev/null 2>&1 && return 0
  fi
  printf '%s' "$SW_REGISTRY_JSON" | jq -e --argjson labels "${labels:-[]}" \
    '.[] | select(.state == "open") | select((.block.go // false) == true) | select((.block.label // "") != "") | select($labels | index(.block.label))' \
    >/dev/null 2>&1 && return 0
  return 1
}

# sw_repo_list — DISPATCH_REPOS ∪ SCAN_ONLY_REPOS, one "owner/repo" per line, deduped (same set reconcile-status.sh scans).
sw_repo_list() {
  local e r seen=" "
  for e in ${DISPATCH_REPOS[@]+"${DISPATCH_REPOS[@]}"} ${SCAN_ONLY_REPOS[@]+"${SCAN_ONLY_REPOS[@]}"}; do
    r="${e%%:*}"
    [ -n "$r" ] || continue
    case "$seen" in *" $r "*) continue ;; esac
    seen="$seen$r "
    printf '%s\n' "$r"
  done
}

# sw_stale_agent_go <hours> <threshold_secs> — AC3(a): log one line per open agent-go ticket, in a scanned
# repo, idle longer than the threshold and not covered by an approved goal. Lazy: coverage/marker lookups
# only run once a ticket's updatedAt alone already clears the threshold.
sw_stale_agent_go() {
  local threshold=$1 repo list rc
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    list=$(gh issue list --repo "$repo" --state open --label "$LABEL_GO" --json number,updatedAt,milestone,labels 2>/dev/null </dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then
      slog "[stale-digest] $repo — agent-go list read failed"
      sw_alert "agent-go list ($repo)"
      continue
    fi
    [ -n "$list" ] || continue
    while IFS=$'\t' read -r num upd ms labels_json; do
      [ -n "$num" ] || continue
      local upd_ep age_s mts mts_ep cov_rc
      upd_ep=$(to_epoch "$upd")
      age_s=$(( $(date +%s) - upd_ep ))
      [ "$age_s" -ge "$threshold" ] || continue   # fresh enough by updatedAt alone — never fetch comments
      mts=$(sw_marker_ts "$repo" "$num") && [ -n "$mts" ] && { mts_ep=$(to_epoch "$mts"); [ "$mts_ep" -gt "$upd_ep" ] && age_s=$(( $(date +%s) - mts_ep )); }
      [ "$age_s" -ge "$threshold" ] || continue
      sw_covered "$repo" "$ms" "$labels_json"; cov_rc=$?
      [ "$cov_rc" -eq 0 ] && continue   # covered by an approved goal
      if [ "$cov_rc" -eq 2 ]; then
        slog "[stale-digest] $repo#$num — goal coverage check failed, skipping"
        sw_alert "goal coverage check ($repo#$num)"
        continue
      fi
      slog "[stale-digest] $repo#$num — agent-go idle $((age_s / 3600))h, no approved goal covers it"
    done <<SWLIST
$(printf '%s' "$list" | jq -r '.[] | [.number, (.updatedAt // ""), ((.milestone.number // "") | tostring), ([.labels[].name] | tojson)] | @tsv')
SWLIST
  done <<SWREPOS
$(sw_repo_list)
SWREPOS
}

# sw_hold_class <run_key> <repo dir> <issue> → ci_red|ci_pending|merge_conflict|<other>|empty, local state
# first (the .alert text written when the hold was parked), falling back to one issue read + blocked_class_of
# only when the alert text does not carry the class (e.g. the retry-cap-spent or #484 "waiting on JP" hand-off).
sw_hold_class() {
  local rk=$1 repo=$2 issue=$3 cls="" info
  if [ -s "$PIPE/orch-$rk.alert" ]; then
    cls=$(sed -nE "s/.*auto-retry \\(($(autoretry_classes))\\).*/\\1/p" "$PIPE/orch-$rk.alert" 2>/dev/null | head -1)
  fi
  [ -n "$cls" ] && { printf '%s\n' "$cls"; return 0; }
  info=$(issue_info_rest "$repo" "$issue") || { echo "ERR"; return 1; }
  cls=$(blocked_class_of "$info")
  printf '%s\n' "$cls"
}

# sw_stuck_holds <threshold_secs> — AC3(b): log one line per open issue sitting in a ci_red/ci_pending/
# merge_conflict hold (orch-<rk>.held) longer than the threshold. Local state only, except the one-issue-read
# fallback in sw_hold_class above.
sw_stuck_holds() {
  local threshold=$1 f rk issue repo held_at held_age cls owner_repo
  for f in "$PIPE"/orch-*.held; do
    [ -e "$f" ] || break
    rk=$(basename "$f" .held); rk=${rk#orch-}; issue=${rk##*-}
    repo=$(repo_dir_current "$(cat "$PIPE/orch-$rk.repo" 2>/dev/null || echo "")")   # #792: old checkout dir names map to the renamed sibling
    [ -n "$repo" ] || continue
    held_at=$(_rs_mtime "$f")
    [ -n "$held_at" ] || continue
    held_age=$(( $(date +%s) - held_at ))
    [ "$held_age" -ge "$threshold" ] || continue
    cls=$(sw_hold_class "$rk" "$repo" "$issue")
    if [ "$cls" = ERR ]; then
      owner_repo=$(cd "$repo" 2>/dev/null && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null </dev/null) || owner_repo="$repo"
      slog "[stale-digest] ${owner_repo:-$repo}#$issue — hold-class read failed"
      sw_alert "hold read (${owner_repo:-$repo}#$issue)"
      continue
    fi
    case "$cls" in
      ci_red|ci_pending|merge_conflict)
        owner_repo=$(cd "$repo" 2>/dev/null && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null </dev/null) || owner_repo="$repo"
        slog "[stale-digest] ${owner_repo:-$repo}#$issue — stuck in $cls hold for $((held_age / 3600))h" ;;
    esac
  done
}

# sw_disk_pressure — AC3(c): one WARN slog line when the filesystem holding ~/.claude/pipeline is >= 85% full.
sw_disk_pressure() {
  local target="$HOME/.claude/pipeline" out pct
  [ -d "$target" ] || target="$HOME"
  out=$(df -P "$target" 2>/dev/null | awk 'NR==2 {print $5}' | tr -d '%')
  case "$out" in
    ''|*[!0-9]*)
      slog "[stale-digest] disk usage check failed (df unreadable)"
      sw_alert "disk usage check" ;;
    *)
      [ "$out" -ge 85 ] && slog "[stale-digest] WARN disk usage ${out}% on the filesystem holding $target" ;;
  esac
}

# --- Unowned staff feedback (#676) ---------------------------------------------------------------
# A feedback ticket nobody is working on used to sit unseen for days. Reported here, never acted on (no GitHub write);
# the only local write is the per-repo Slack stamp below.
SW_FEEDBACK_NOTIFY_SECS=86400   # one #engineering message per repo per day, or sooner when the set of tickets changes

# sw_tags [route] — release (commit SHA) / environment (host) / route tags of a failure line (default route: the digest's)
sw_tags() {
  printf 'release=%s environment=%s route=%s' "$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown)" "$(hostname -s 2>/dev/null || echo unknown)" "${1:-supervisor-tick}"
}

# sw_repo_dir <owner/repo> → this host's checkout of it (DISPATCH_REPOS), else the name itself (a path that does not exist)
sw_repo_dir() {
  local e
  for e in ${DISPATCH_REPOS[@]+"${DISPATCH_REPOS[@]}"}; do
    [ "${e%%:*}" = "$1" ] || continue
    e="${e#*:}"; printf '%s' "${e/#\~/$HOME}"; return 0
  done
  printf '%s' "$1"
}

# sw_has_local_run <owner/repo> <issue> → 0 when this host has a live or pending run of the ticket: an intake or spec run,
# a live orchestrator, a queued launch or a hold.
sw_has_local_run() {
  local o=${1//\//_} rk
  rk=$(run_key "$1" "$2")
  [ -e "$PIPE/intake-$o-$2.id" ] || [ -e "$PIPE/spec-$o-$2.id" ] && return 0
  [ -f "$PIPE/orch-$rk.pid" ] && kill -0 "$(cat "$PIPE/orch-$rk.pid" 2>/dev/null)" 2>/dev/null && return 0
  [ -e "$QUEUE/orch-$rk.json" ] || [ -e "$PIPE/orch-$rk.held" ] && return 0
  return 1
}

# sw_feedback_gate <owner/repo> <issue> → latest_marker's output for the ticket (the gate marker's first line, "none" when
# there is no routing marker; a later delivery-lead decision on a 2nd line) from ONE comments read. The issue author is read
# only when a [jp] marker is in the thread (latest_marker's own rule). Returns 1 when the read failed.
sw_feedback_gate() {
  local raw author="" out
  raw=$(gh api "repos/$1/issues/$2/comments?per_page=100" --paginate 2>/dev/null </dev/null) || return 1
  [ -n "$raw" ] || return 1
  if grep -qE 'SKIP MOCKUPS|\[jp\] (MOCKUPS APPROVED|GO)' <<< "$raw"; then
    author=$(gh api "repos/$1/issues/$2" 2>/dev/null </dev/null | jq -r '.user.login // empty' 2>/dev/null) || author=""
  fi
  out=$(latest_marker "$1" "$2" "$raw" "$author") || return 1
  case "$out" in ''|'?'*) return 1 ;; esac
  printf '%s\n' "$out"
}

# sw_unowned_feedback <threshold_secs> — one line per open feedback ticket that is idle past the threshold and has no owner:
#   user-feedback-intake  no agent-in-progress label                                    → "intake not picked up"
#   user-feedback         none of agent-go / agent-in-progress / agent-proposed / user-feedback-needs-spec, and its gate marker
#                         is absent ("never started …") or is neither a gate nor done ("stopped mid-pipeline after <marker>")
# and no live or pending run on this host (sw_has_local_run). Two list reads per repo; the comments read happens only after
# the cheaper checks passed. One #engineering message per repo, at most once per SW_FEEDBACK_NOTIFY_SECS or when the set of
# unowned tickets changes ($PIPE/stale-feedback-<owner_repo>.notified holds the sorted refs).
sw_unowned_feedback() {
  local threshold=$1 hours repo rows rc now kind num upd labels upd_ep age_s reason m gate decision rk tk
  local refs incomplete stamp set_now prev last n shown
  hours=$((threshold / 3600))
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    rows=$(
      set -o pipefail
      for kind in intake feedback; do
        if [ "$kind" = intake ]; then labels=user-feedback-intake; else labels=$LABEL_FEEDBACK; fi
        gh issue list --repo "$repo" --state open --label "$labels" --limit 300 --json number,updatedAt,labels 2>/dev/null </dev/null \
          | jq -r --arg k "$kind" '.[] | [$k, .number, (.updatedAt // "-"), ([.labels[]?.name] | join(",") | if . == "" then "-" else . end)] | @tsv' 2>/dev/null \
          || exit 1
      done
    ); rc=$?
    if [ "$rc" -ne 0 ]; then
      slog "[stale-digest] $repo — feedback list read failed; $(sw_tags)"
      sw_alert "feedback list ($repo)"
      continue
    fi
    refs=""; incomplete=0; now=$(date +%s)
    while IFS=$'\t' read -r kind num upd labels; do
      case "$num" in ''|*[!0-9]*) continue ;; esac
      [ "$upd" != "-" ] || continue
      upd_ep=$(to_epoch "$upd"); [ "$upd_ep" -gt 0 ] || continue
      age_s=$(( now - upd_ep ))
      [ "$age_s" -ge "$threshold" ] || continue
      sw_has_local_run "$repo" "$num" && continue
      if [ "$kind" = intake ]; then
        case ",$labels," in *",$LABEL_IN_PROGRESS,"*) continue ;; esac
        reason="intake not picked up"
      else
        case ",$labels," in
          *",user-feedback-intake,"*) continue ;;   # the intake list above already judged it
          *",$LABEL_GO,"*|*",$LABEL_IN_PROGRESS,"*|*",$LABEL_PROPOSED,"*|*",user-feedback-needs-spec,"*) continue ;;
        esac
        if ! m=$(sw_feedback_gate "$repo" "$num"); then
          incomplete=1
          slog "[stale-digest] $repo#$num — feedback marker read failed; $(sw_tags)"
          sw_alert "feedback marker ($repo#$num)"
          continue
        fi
        gate=$(sed -n 1p <<< "$m"); decision=$(sed -n 2p <<< "$m")
        if [ "$gate" = none ]; then
          reason="never started (no approval label, no marker)"
        else
          rk=$(run_key "$repo" "$num")   # terminal_kind reads $rk (the run's .start, for the BLOCKED grace window)
          tk=$(terminal_kind "$gate" "$num" "$decision" "$(sw_repo_dir "$repo")" </dev/null)
          [ -z "$tk" ] || continue       # a gate (waiting on JP), done or inside the grace window: it has an owner
          reason="stopped mid-pipeline after $(printf '%s' "$gate" | cut -c1-160)"
        fi
      fi
      slog "[stale-digest] $repo#$num — feedback unowned $((age_s / 3600))h: $reason"
      refs="$refs$num"$'\n'
    done <<SWFB
$rows
SWFB
    [ "$incomplete" -eq 0 ] || continue   # a ticket could not be judged: leave the Slack stamp alone this run
    stamp="$PIPE/stale-feedback-${repo//\//_}.notified"
    if [ -z "$refs" ]; then rm -f "$stamp"; continue; fi
    set_now=$(printf '%s' "$refs" | sort -n | sed 's/^/#/' | tr '\n' ' '); set_now=${set_now% }
    prev=$(cat "$stamp" 2>/dev/null) || prev=""
    last=$(_rs_mtime "$stamp")
    if [ "$set_now" != "$prev" ] || [ -z "$last" ] || [ $(( now - last )) -ge "$SW_FEEDBACK_NOTIFY_SECS" ]; then
      n=$(printf '%s' "$refs" | grep -c .)
      shown=$(printf '%s' "$refs" | sort -n | head -30 | sed 's/^/#/' | tr '\n' ',' | sed -e 's/,$//' -e 's/,/, /g')
      [ "$n" -le 30 ] || shown="$shown, +$((n - 30)) more"
      notify_engineering 0 ":mag:" "$n feedback tickets with no owner for more than ${hours}h: $shown" "$repo" </dev/null
      printf '%s\n' "$set_now" > "$stamp"
    fi
  done <<SWREPOS
$(sw_repo_list)
SWREPOS
}

# stale_work_digest — the whole step (AC1/AC2): throttled to once per STALE_DIGEST_INTERVAL_SECS, read-only,
# never blocks or delays the dispatch steps that already ran earlier in this tick (AC8). Never fails the tick.
stale_work_digest() {
  local stamp="$PIPE/stale-work-digest.stamp" last hours threshold
  last=$(_rs_mtime "$stamp")
  if [ -n "$last" ] && [ $(( $(date +%s) - last )) -lt "$STALE_DIGEST_INTERVAL_SECS" ]; then return 0; fi
  touch "$stamp" 2>/dev/null || true   # throttle a failing pass too, like reconcile-status.sh

  hours="${STALE_WORK_HOURS:-4}"
  case "$hours" in ''|*[!0-9]*) hours=4 ;; esac
  threshold=$((hours * 3600))

  SW_ALERTED=0; SW_REGISTRY_LOADED=0; SW_REGISTRY_JSON=""
  sw_stale_agent_go "$threshold"
  sw_stuck_holds "$threshold"
  sw_disk_pressure
  sw_unowned_feedback "$threshold"
  return 0
}

# #115 begin
# rejected_ok <repo dir> <issue> → 0 when the newest REJECTED is a real terminal outcome; otherwise logs it as inert (routing unchanged).
rejected_ok() {
  local repo=$1 issue=$2 why
  why=$(cd "$repo" 2>/dev/null && gh issue view "$issue" --json labels,comments 2>/dev/null | jq -r '
    ([.comments[].body | split("\n")] | map(select(.[0] | test("^\\*\\*\\[(product-manager|fullstack-developer)\\] REJECTED(\\*\\*|:| |$)"))) | last) as $r
    | if ([.labels[].name] | index("user-feedback") | not) then "no user-feedback label"
      elif $r == null then "no REJECTED from an allowed agent"
      elif ($r[1] // "" | rtrimstr("\r") | test("^Reason: (not-a-bug|cannot-reproduce|needs-spec|duplicate of #[0-9]+)$") | not) then "unknown or missing Reason"
      else "ok" end') || why="?"
  [ "$why" = ok ] && return 0
  slog "[rejected] #$issue — REJECTED marker inert: $why"; return 1
}
# #115 end
# "done" covers DEPLOYED / DEPLOYED TO STAGING / APPLIED and the architect's SPLIT (children run their own pipelines; #118).
# "done" here means the pipeline RUN is over, not that the ticket is on production: a deployer merge to staging ends the run
# too. Goal scope counting (goal-lib.sh _goal_ticket_eval) reads the DEPLOYED body and keeps a staging merge out of "delivered".
# terminal_kind <gate marker> <issue> [<delivery-lead marker posted after it>] [<repo dir>] → prints "done" / "gate" /
# "grace" (BLOCKED inside the grace window: wait) / "" (not terminal). It judges the GATE marker. A later
# `[delivery-lead] DECISION` / `JP CONFIRMED` (legacy spelling `[project-manager]` accepted) lifts exactly one gate — a code-track BLOCKED — so the run takes the
# normal restart path and the orchestrator validates and relays the decision. It never lifts MOCKUPS PENDING APPROVAL,
# AWAITING GO, EFFORT APPROVAL NEEDED or an infra-reviewer BLOCKED. An infra planner/operator BLOCKED is lifted only when
# infra_staging_only holds (staging-only ticket, no JP-only item; claude-agents#89); otherwise it stays with JP.
terminal_kind() {
  local marker=$1 issue=${2:-} decision=${3:-} repo=${4:-.}
  marker=${marker%%\*\*}   # markers are bold ("**[deployer] DEPLOYED**"): strip the trailing bold so the $-anchors below match
  [[ "$marker" =~ \]\ (DEPLOYED|DEPLOYED\ TO\ STAGING|APPLIED|SPLIT)$ ]] && { echo done; return; }
  [[ "$marker" =~ \]\ REJECTED ]] && { rejected_ok "$repo" "$issue" && echo done || echo ""; return; }   # #115: valid only on user-feedback, from PM/developer, with a known Reason
  [[ "$marker" =~ \]\ (MOCKUPS\ PENDING\ APPROVAL|AWAITING\ GO|EFFORT\ APPROVAL\ NEEDED)$ ]] && { echo gate; return; }
  if [[ "$marker" =~ \]\ BLOCKED ]]; then
    # delegated decision recorded after a code-track BLOCKED: not a gate. An infra planner/operator BLOCKED is lifted
    # only when infra_staging_only succeeds (claude-agents#89); infra-reviewer BLOCKED always stays a gate.
    if [ -n "$decision" ]; then
      if ! [[ "$marker" =~ ^\*\*\[infra- ]]; then echo ""; return; fi
      if [[ "$marker" =~ ^\*\*\[infra-(planner|operator)\] ]]; then
        local orepo burl
        orepo=$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null)
        burl=$(gh issue view "$issue" --repo "$orepo" --json comments --jq \
          '[.comments[] | select(.body | split("\n")[0] | test("^\\*\\*\\[infra-(planner|operator)\\] BLOCKED"))] | last | .url' 2>/dev/null)
        if [ -n "$orepo" ] && [ -n "$burl" ] && infra_staging_only "$orepo" "$issue" "$burl"; then echo ""; return; fi
      fi
    fi
    # BLOCKED gets a grace period — false BLOCKEDs from subagent races resolve within minutes
    if [ -n "$issue" ] && [ -f "$PIPE/orch-$rk.start" ]; then
      local age=$(( $(date +%s) - $(to_epoch "$(cat "$PIPE/orch-$rk.start")") ))
      if [ "$age" -lt "$GRACE_PERIOD_SECS" ]; then
        slog "[grace] #$issue — BLOCKED marker seen but run is ${age}s old (<${GRACE_PERIOD_SECS}s), waiting"
        echo grace; return
      fi
    fi
    echo gate; return
  fi
  echo ""
}

# infra_staging_only <owner/repo> <issue> <blocked-comment-url> → 0 when a staging-only infra BLOCKED may be resumed by a
# delegated decision, 1 otherwise (claude-agents#89). All must hold: the BLOCKED is an infra-planner/operator one (not
# "Held: blocked by", not JP-only: prod/spend/secret/external comms); the issue body has a line exactly
# `Scope: staging-only`; the latest PLAN READY has no prod target step; a later `[delivery-lead]` (or legacy `[project-manager]`) `DECISION`/`JP CONFIRMED`
# has a `Resolves:` line (any position, see decision_resolves_id) naming that comment.
infra_staging_only() {
  local owner_repo=$1 issue=$2 url=$3 json want cand
  want=${url##*issuecomment-}; [[ "$want" =~ ^[0-9]+$ ]] || return 1
  json=$(gh issue view "$issue" --repo "$owner_repo" --json body,comments 2>/dev/null) || return 1
  printf '%s' "$json" | jq -e --arg url "$url" '
    def l1: (.body | split("\n")[0] | rtrimstr("\r"));
    ([.body | split("\n")[] | rtrimstr("\r") | select(. == "Scope: staging-only")] | length > 0) as $scoped
    | (.comments | map(select(.url == $url)) | first) as $b
    | if ($scoped | not) or $b == null then false else
      ($b | l1 | test("^\\*\\*\\[infra-(planner|operator)\\] BLOCKED")) as $kind
      | ($b.body | test("held: blocked by|\\bprod(uction)?\\b|\\bspend|\\bsecret|who gets access|external communication"; "i") | not) as $safe
      | ([.comments[] | select(l1 | test("\\[infra-planner\\] PLAN READY"))] | last) as $plan
      | (($plan == null) or ($plan.body | test("(target|environment|env)\\s*:\\s*prod|prod step"; "i") | not)) as $planok
      | $kind and $safe and $planok end' >/dev/null 2>&1 || return 1
  # a later delegated decision whose Resolves: target (position-independent, shared helper) is this BLOCKED
  while IFS= read -r cand; do
    [ "$(decision_resolves_id "$(printf '%s' "$cand" | base64 -d)")" = "$want" ] && return 0
  done < <(printf '%s' "$json" | jq -r --arg url "$url" '
    def l1: (.body | split("\n")[0] | rtrimstr("\r"));
    (.comments | map(select(.url == $url)) | first) as $b
    | .comments[] | select((l1 == "**[delivery-lead] DECISION**" or l1 == "**[delivery-lead] JP CONFIRMED**"
        or l1 == "**[project-manager] DECISION**" or l1 == "**[project-manager] JP CONFIRMED**")   # legacy spelling
        and .createdAt > $b.createdAt) | .body | @base64' 2>/dev/null)
  return 1
}

slack_thread_for() {  # <owner/repo> <issue> → "<channel> <ts>" from the last "**[pipeline-bridge] NOTE** slack-thread: <channel>:<ts>" comment, only if <channel> is $SLACK_ENGINEERING_CHANNEL; else nothing
  local owner_repo=$1 issue=$2 prefix line ch ts
  prefix='**[pipeline-bridge] NOTE** slack-thread: '
  line=$(gh issue view "$issue" --repo "$owner_repo" --json comments \
    --jq '[.comments[] | .body | split("\n")[0] | select(startswith("**[pipeline-bridge] NOTE** slack-thread: "))] | last // empty' 2>/dev/null) || return 0
  line=${line%$'\r'}
  [ -n "$line" ] || return 0
  line=${line#"$prefix"}
  ch=${line%%:*}
  ts=${line#*:}
  [ -n "$ch" ] && [ -n "$ts" ] && [ "$ch" != "$line" ] || return 0
  [ "$ch" = "${SLACK_ENGINEERING_CHANNEL:-}" ] || return 0
  printf '%s %s\n' "$ch" "$ts"
}

notify_engineering() {  # post a pipeline event to #engineering; requires SLACK_BOT_TOKEN + SLACK_ENGINEERING_CHANNEL
  local issue=$1 emoji=$2 reason=$3 owner_repo=$4
  [ -z "${SLACK_BOT_TOKEN:-}" ] || [ -z "${SLACK_ENGINEERING_CHANNEL:-}" ] && return 0
  local link="https://github.com/$owner_repo/issues/$issue"
  local msg="$emoji <$link|#$issue> — $reason"
  local payload thread thread_ts
  thread=$(slack_thread_for "$owner_repo" "$issue" 2>/dev/null) || thread=""
  thread_ts=${thread#* }
  if [ -n "$thread" ]; then
    payload=$(jq -n --arg ch "$SLACK_ENGINEERING_CHANNEL" --arg txt "$msg" --arg ts "$thread_ts" \
      '{channel: $ch, text: $txt, unfurl_links: false, thread_ts: $ts}')
  else
    payload=$(jq -n --arg ch "$SLACK_ENGINEERING_CHANNEL" --arg txt "$msg" \
      '{channel: $ch, text: $txt, unfurl_links: false}')
  fi
  local resp
  resp=$(curl -s --max-time 10 -X POST -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
    -H "Content-Type: application/json" -d "$payload" https://slack.com/api/chat.postMessage 2>/dev/null) || true
  if echo "$resp" | python3 -c "import json,sys; sys.exit(0 if json.load(sys.stdin).get('ok') else 1)" 2>/dev/null; then
    slog "[slack] #$issue — posted to engineering"
  else
    slog "[slack] #$issue — post failed: $(echo "$resp" | python3 -c "import json,sys; print(json.load(sys.stdin).get('error','unknown'))" 2>/dev/null || echo 'curl error')"
    return 1   # #677: the JP-gate reminder retries a failed post; every other caller ignores the status
  fi
}

clear_in_progress() {  # <repo> <issue> <why> <run_key> — idempotent; one gh call per run key, remembered in a marker file
  local repo=$1 issue=$2 why=$3 rk=$4
  [ -f "$PIPE/orch-$rk.label-cleared" ] && return 0
  [ -f "$PIPE/orch-$rk.label-clear-tried" ] && return 0   # #808: a failed attempt is not retried every tick
  # #808: one attempt per run key, whatever the result (a label that does not exist in the repo fails every time, and each failed
  # edit counts as a write that flushes the gh-budget read cache). A failed attempt leaves .label-clear-tried, NOT .label-cleared:
  # launcher.sh reads .label-cleared as "this machine released the label, so a label still present means another machine drives it"
  # and would refuse a manual relaunch after a transient failure. The step-4 label reconcile remains the backstop.
  local err
  if err=$(cd "$repo" 2>/dev/null && gh issue edit "$issue" --remove-label "$LABEL_IN_PROGRESS" 2>&1 >/dev/null); then
    slog "[label] #$issue — removed $LABEL_IN_PROGRESS ($why)"
    touch "$PIPE/orch-$rk.label-cleared"
  else
    slog "[label] #$issue — remove failed ($(gh_err_line <(printf '%s\n' "$err")))"
    touch "$PIPE/orch-$rk.label-clear-tried"
  fi
}

do_launch() {  # <repo> <issue> <extra> <restart_n> <reason> <queue_wait_s> <run_key>
  local repo=$1 issue=$2 extra=$3 restart_n=${4:-0} reason=${5:-manual} queue_wait_s=${6:-} rk=${7:-}
  [ -n "$rk" ] || rk=$(rk_of "$repo" "$issue")
  local owner_repo prompt title preamble=""

  # #438: the single launch funnel arbitrates the cross-host claim itself, so no path (queue, auto-restart, loop-cap
  # resume) can start a ticket the other host already holds. Same comment shape and CLAIM_WINDOW_SECS expiry as dispatch.
  # Returns 1 = lost to another host or a direct-route repo (caller drops the queue entry), 2 = claim could not be posted/read
  # (fail closed, retry).
  local claim_win
  owner_repo=$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || true)
  [ -n "$owner_repo" ] || owner_repo=$(git -C "$repo" remote get-url origin 2>/dev/null | sed -E 's#^.*github\.com[:/]##; s#\.git$##')
  [ -n "$owner_repo" ] || owner_repo=unknown
  # #882: a direct-route repo (DIRECT_ROUTE_REPOS, config.sh) is never launched by the supervisor, whatever queued it (queue,
  # auto-restart, loop-cap resume, answered, auto-retry): refused before the pid reservation, the claim comment and the spawn.
  if direct_route_repo "$owner_repo"; then
    slog "[launch-skip] #$issue — $owner_repo is a direct-route repo, never launched by the supervisor (#882); dropping the queue entry"
    return 1
  fi
  # #451: reserve the pid file before the claim wait; a live pid that is not ours means another launcher already holds it.
  local held_pid; held_pid=$(cat "$PIPE/orch-$rk.pid" 2>/dev/null || true)
  if [ -n "$held_pid" ] && [ "$held_pid" != "$$" ] && kill -0 "$held_pid" 2>/dev/null; then
    slog "[launch-skip] #$issue — another launcher holds the pid file"; launch_skip "$issue" supervisor; return 1
  fi
  pid_reserve "$rk"
  pid_reserve_trap "$rk" 143   # a TERM during the settle wait must not leave the supervisor's dead pid behind (#22)
  local claim_err claim_rc
  claim_err=$(mktemp "${TMPDIR:-/tmp}/claim-err.XXXXXX")
  gh api "repos/$owner_repo/issues/$issue/comments" -f body="**[supervisor] NOTE** claim: $HOST $(date -u +%FT%TZ)" >/dev/null 2>"$claim_err" \
    || { claim_rc=$?; slog "[launch] #$issue — claim comment failed rc=$claim_rc: $(gh_err_line "$claim_err"); not launching (will retry)"; rm -f "$claim_err"; pid_reserve_restore "$rk"; return 2; }
  rm -f "$claim_err"
  sleep "$CLAIM_SETTLE_SECS"
  claim_win=$(claim_winner_rest "$owner_repo" "$issue") \
    || { slog "[launch] #$issue — claim lookup failed; not launching (will retry)"; pid_reserve_restore "$rk"; return 2; }
  if [ -n "$claim_win" ] && [ "$claim_win" != "$HOST" ]; then
    slog "[launch] #$issue — lost claim to $claim_win; not launching (running there)"
    pid_reserve_restore "$rk"; return 1
  fi

  # Ticket title for the status board (#29): launcher.sh normally wrote it at launch and restarts reuse that
  # file; fetch only when it is missing. A failed or empty fetch leaves no file and never blocks the launch.
  if [ ! -f "$PIPE/orch-$rk.title" ]; then
    write_title_marker "$repo" "$issue" 0 "$rk"   # one gh issue view --json title,comments (title + marker)
  fi

  if [ "$restart_n" -gt 0 ]; then
    preamble="AUTO-RESTART #$restart_n: a previous orchestrator process exited without reaching a terminal state. Verify branch/PR/comment state with gh before dispatching anything. Never redo a completed stage. "
    # #178 begin
    # .cap-exit is written only by the stage-wait deferral in the main tick, which requires exit 0, a live stage
    # and the orchestrator's own cap-exit terminal row. A silent exit 0 has no such row and keeps the fault wording.
    if [ -f "$PIPE/orch-$rk.cap-exit" ]; then
      preamble="AUTO-RESTART #$restart_n: the previous orchestrator process stopped waiting at a stage's time cap (normal, not a fault; do not report it as a technical problem). Verify branch/PR/comment state with gh before dispatching anything. Never redo a completed stage. "
    fi
    # #178 end
  fi
  # #178 begin
  rm -f "$PIPE/orch-$rk.cap-exit"   # every launch consumes the signal
  # #178 end

  # Same launch shape as launcher.sh: the headless session IS the orchestrator (--agent), no Agent() call.
  prompt="Drive $owner_repo#$issue through the pipeline. Repo: $repo. Read the latest marker on the issue and continue from there. ${preamble}${extra}"

  if ! pid_reserve_held "$rk"; then
    slog "[launch-skip] #$issue — another launcher holds the pid file"; launch_skip "$issue" supervisor; pid_reserve_done; return 1
  fi
  printf '\n===== [%s] LAUNCH issue=%s reason=%s restart=%s =====\n' "$(date -u +%FT%TZ)" "$issue" "$reason" "$restart_n" >> "$PIPE/orch-$rk.log"
  rm -f "$PIPE/orch-$rk.exit"   # a killed run never writes it; a stale value would be reported as this run's (#38)
  cd "$repo"
  # Double-forked (like the intake and spec launches): the run is not a child of the tick, so nothing that stops the tick (the #796 hard
  # stop, a kill of the tick's process group) can reach it. The subshell records the run's pid.
  ( CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 nohup $SETSID bash -c '
    echo 300 > /proc/self/oom_score_adj 2>/dev/null
    claude --dangerously-skip-permissions --agent orchestrator -p "$1"
    echo $? > "$2"
  ' _ "$prompt" "$PIPE/orch-$rk.exit" >> "$PIPE/orch-$rk.log" 2>&1 9>&- & echo $! > "$PIPE/orch-$rk.pid" ) 9>&-

  pid_reserve_done
  echo "$repo" > "$PIPE/orch-$rk.repo"
  [ -f "$PIPE/orch-$rk.start" ] || date -u +%FT%TZ > "$PIPE/orch-$rk.start"
  date -u +%FT%TZ > "$PIPE/orch-$rk.launched-at"
  rm -f "$PIPE/orch-$rk.label-cleared" "$PIPE/orch-$rk.label-clear-tried"
  local ev_reason=manual
  case "$reason" in auto-restart) ev_reason=auto-restart ;; queued) ev_reason=queue ;; esac
  log_run_launch "$owner_repo" "$issue" "$ev_reason" "$restart_n" "$queue_wait_s" "$rk"

  slog "[launch] #$issue pid=$(cat "$PIPE/orch-$rk.pid" 2>/dev/null) reason=$reason restart=$restart_n mem=$(mem_available_mb)MB running=$(count_running)/$MAX_CONCURRENT"
}

file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# log_run_exit <repo dir> <issue> <run_key> — the one writer of run_exit (design #138): classify the exit of a launched run
# (stopped > rate_limited > killed > error > normal), append the row, write .exit-class ("<class> <limit_kind|->"),
# touch .exit-logged. Never fails the tick.
log_run_exit() {
  local repo=$1 issue=$2 rk=$3 rid ex="" cls lk="" last_line seg exf="$PIPE/orch-$3.exit" lf="$PIPE/orch-$3.log"
  local launched dur now owner_repo
  rid=$(cat "$PIPE/orch-$rk.run-id" 2>/dev/null) || return 0
  ! type agents_down_exit >/dev/null 2>&1 || agents_down_exit "$lf" "$exf"   # #837: an auth / spend-limit exit raises, a success clears
  [ -f "$exf" ] && ex=$(tr -dc '0-9' < "$exf")
  last_line=""; seg=$(mktemp "${TMPDIR:-/tmp}/run-exit.XXXXXX" 2>/dev/null) || seg=""
  if [ -n "$seg" ] && [ -f "$lf" ]; then
    last_launch_segment_line "$lf" > "$seg" 2>/dev/null
    last_line=$(cat "$seg" 2>/dev/null)
  fi
  if [ -f "$PIPE/orch-$rk.stopped" ]; then cls=stopped
  elif [ -n "$seg" ] && lk=$(limit_kind_of "$seg") && [ -n "$lk" ]; then cls=rate_limited
  elif [ ! -f "$exf" ]; then cls=killed
  elif [ "${ex:-0}" != 0 ]; then cls=error
  else cls=normal; fi
  [ "$cls" = rate_limited ] || lk=""
  [ -n "$seg" ] && rm -f "$seg"
  now=$(date +%s)
  launched=$(to_epoch "$(cat "$PIPE/orch-$rk.launched-at" 2>/dev/null)")
  if [ "$launched" -gt 0 ] 2>/dev/null; then
    if [ -f "$exf" ]; then dur=$(( $(file_mtime "$exf") - launched )); else dur=$((now - launched)); fi
    [ "$dur" -ge 0 ] 2>/dev/null || dur=0
  else dur=null; fi
  owner_repo=$(cd "$repo" 2>/dev/null && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null </dev/null) || owner_repo=""
  [ -n "$owner_repo" ] || owner_repo=unknown
  pipeline_event run_exit --arg run_id "$rid" --arg repo "$owner_repo" --argjson issue "$issue" \
    --argjson exit_code "${ex:-null}" --arg class "$cls" \
    --argjson limit_kind "$([ -n "$lk" ] && jq -nc --arg v "$lk" '$v' || echo null)" \
    --argjson dur_s "$dur" --arg last_line "${last_line:0:200}"
  printf '%s %s\n' "$cls" "${lk:--}" > "$PIPE/orch-$rk.exit-class" 2>/dev/null || true
  touch "$PIPE/orch-$rk.exit-logged" 2>/dev/null || true
  return 0
}

escalate() {  # <repo> <issue> <restarts file> <run_key>
  local repo=$1 issue=$2 restarts_file=$3 rk=$4
  local owner_repo history_text

  owner_repo=$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")
  history_text=$(python3 -c "
import json, sys
try:
    d = json.load(open('$restarts_file'))
    for h in d.get('history', []):
        print(f\"| {h.get('ts','?')} | exit {h.get('exit','?')} | {h.get('marker','?')} |\")
except: pass
" 2>/dev/null)

  (cd "$repo" && gh issue comment "$issue" --body "$(cat <<EOC
**[supervisor] NOTE**

This orchestrator has been auto-restarted multiple times without making progress. Pausing automatic restarts — manual intervention needed.

| Time | Exit | Marker |
|---|---|---|
$history_text

Relaunch manually with \`launcher.sh $repo $issue\` after investigating.
EOC
)") 2>/dev/null

  touch_held "$PIPE/orch-$rk.held"
  rm -f "$QUEUE/orch-$rk.json"
  printf '%s Pipeline #%s held — needs manual relaunch after investigation (%s)\n' "$(date -u +%FT%TZ)" "$issue" "$owner_repo" > "$PIPE/orch-$rk.alert"
  slog "[escalate] #$issue — too many restarts without progress (queue entry purged)"
  report_status_async "escalate"   # event push: run held (design #10 §4.4)
  notify_engineering "$issue" ":rotating_light:" "Stalled — restarted multiple times without progress. Needs investigation." "$owner_repo"
}

# #178 begin
# cap_exit_row <repo dir> <issue> <run_key> — 0 when runs.jsonl holds a terminal row for this repo+issue, written at or after
# this launch, whose next_action is the orchestrator's stage-cap hand-off. Any read/parse problem -> 1 (counted).
cap_exit_row() {
  local repo=$1 issue=$2 rk=$3 since owner_repo
  since=$(cat "$PIPE/orch-$rk.launched-at" 2>/dev/null || cat "$PIPE/orch-$rk.start" 2>/dev/null)
  [ -n "$since" ] && [ -f "$HOME/.claude/pipeline/runs.jsonl" ] || return 1
  owner_repo=$(cd "$repo" 2>/dev/null && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null </dev/null)
  [ -n "$owner_repo" ] || owner_repo=$(git -C "$repo" remote get-url origin 2>/dev/null | sed -E 's#^.*github\.com[:/]##; s#\.git$##')
  [ -n "$owner_repo" ] || return 1
  python3 - "$HOME/.claude/pipeline/runs.jsonl" "$issue" "$since" "$owner_repo" <<'PY' 2>/dev/null
import json, sys
path, issue, since, repo = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
for line in open(path):
    try: r = json.loads(line)
    except ValueError: continue
    if (r.get("event") == "terminal" and r.get("issue") == issue and r.get("repo") == repo
            and r.get("next_action") == "supervisor relaunch picks up result" and str(r.get("ts", "")) >= since):
        sys.exit(0)
sys.exit(1)
PY
}
# #178 end
# --- Start-gate holds resume by themselves, JP gates are reminded once (#677) ---------------------------------------
# A start-gate (`Depends on <ref> for starting work`) is met when the dependency issue is closed or dep-shipped.sh says it
# shipped to the integration branch. State: orch-<rk>.startgate = the unmet refs, one per line, written only when the
# supervisor's own check found one (so a run that stops for another structural reason is never relaunched in a loop).
# startgate_unmet <repo dir> <refs, one per line> — prints the refs not met yet. Returns 2 on a failed read, printing that ref only.
# A dependency closed as not planned (or as a duplicate) never shipped: like promote_deferred, closure alone does not meet the
# gate and the run stays held for JP.
startgate_unmet() {
  local repo=$1 slug g gr gn st out=""
  slug=$(repo_slug "$repo")
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    case "$g" in "#"*) gr=$slug ;; *) gr=${g%#*} ;; esac; gn=${g##*#}
    st=$(gh api "repos/$gr/issues/$gn" 2>/dev/null </dev/null | jq -r '"\((.state // "") | ascii_upcase) \(.state_reason // "")"' 2>/dev/null) || st=""
    case "$st" in
      "CLOSED not_planned"|"CLOSED duplicate") out="$out$g"$'\n' ;;
      "CLOSED "*) ;;
      "OPEN "*|"REOPENED "*)
        "$HERE/dep-shipped.sh" "$gr" "$gn" >/dev/null 2>&1 </dev/null
        case $? in 0) ;; 1) out="$out$g"$'\n' ;; *) printf '%s\n' "$g"; return 2 ;; esac ;;
      *) printf '%s\n' "$g"; return 2 ;;
    esac
  done <<< "$2"
  printf '%s' "$out"
}
# startgate_hold <repo dir> <issue> <rk> — step 1, on a structural stop: read the start-gate refs from the issue body (same
# parse as goal-lib.sh) and, when at least one is unmet, write them to orch-<rk>.startgate and print them comma-separated.
# A failed gate read writes every ref (step 1b checks again); a failed body read writes nothing (plain structural hold).
startgate_hold() {
  local repo=$1 issue=$2 rk=$3 body refs unmet
  body=$(gh api "repos/$(repo_slug "$repo")/issues/$issue" 2>/dev/null </dev/null | jq -r '.body // ""' 2>/dev/null) || {
    slog "[held] #$issue — start-gate check: issue body read failed; $(sw_tags supervisor/startgate)"
    autoretry_alert "$issue" "start-gate body read" startgate; return 0; }
  refs=$(printf '%s\n' "$body" | grep -oE 'Depends on [A-Za-z0-9._/-]*#[0-9]+ for starting work' | sed -E 's/^Depends on ([^ ]+) for starting work$/\1/' | awk '!seen[$0]++')
  [ -n "$refs" ] || return 0
  unmet=$(startgate_unmet "$repo" "$refs") || unmet=$refs
  [ -n "$unmet" ] || return 0
  printf '%s\n' "$unmet" > "$PIPE/orch-$rk.startgate"
  touch "$PIPE/orch-$rk.autoretry-check" 2>/dev/null || true   # just evaluated: step 1b looks again one throttle window from now
  printf '%s' "$unmet" | tr '\n' ' ' | sed -e 's/ $//' -e 's/ /, /g'
}
# startgate_resume <rk> <issue> <repo dir> — step 1b: at most once per AUTORETRY_THROTTLE_SECS re-check the refs of a held run's
# .startgate. All met: NOTE on the issue, .held / .startgate removed, relaunch queued (the loop-cap resume's queue entry).
# A NOTE that cannot be posted or a failed read leaves the run held for the next pass.
startgate_resume() {
  local rk=$1 issue=$2 repo=$3 f="$PIPE/orch-$1.startgate" stamp="$PIPE/orch-$1.autoretry-check" last refs unmet shown
  last=$(file_mtime "$stamp")
  if [ -n "$last" ] && [ $(( $(date +%s) - last )) -lt "$AUTORETRY_THROTTLE_SECS" ]; then return 0; fi
  touch "$stamp" 2>/dev/null || true   # throttle failed checks too
  refs=$(grep . "$f" 2>/dev/null) || { rm -f "$f"; return 0; }
  unmet=$(startgate_unmet "$repo" "$refs") || {
    slog "[startgate-resume] #$issue — start-gate $unmet read failed, staying held; $(sw_tags supervisor/startgate)"
    autoretry_alert "$issue" "start-gate read" startgate; return 0; }
  [ -z "$unmet" ] || return 0
  shown=$(printf '%s' "$refs" | tr '\n' ' ' | sed -e 's/ $//' -e 's/ /, /g')
  if ! (cd "$repo" && gh issue comment "$issue" --body "**[supervisor] NOTE** start-gate cleared: $shown — relaunching" >/dev/null 2>&1 </dev/null); then
    slog "[startgate-resume] #$issue — NOTE post failed, staying held; $(sw_tags supervisor/startgate)"
    autoretry_alert "$issue" "start-gate NOTE post" startgate; return 0
  fi
  rm -f "$PIPE/orch-$rk.held" "$PIPE/orch-$rk.alert" "$f"
  python3 - "$issue" "$repo" "$QUEUE/orch-$rk.json" "$(date -u +%FT%TZ)" "$PIPE/orch-$rk.extra" <<'PY' 2>/dev/null
import json, sys
issue, repo, out, ts, ex = sys.argv[1:6]
try: extra = open(ex).read()
except Exception: extra = ''
json.dump({'issue': issue, 'repo': repo, 'extra': extra, 'reason': 'queued', 'queued_at': ts, 'not_before': 0}, open(out, 'w'))
PY
  slog "[startgate-resume] #$issue — start-gate cleared: $shown, relaunching"
  report_status_async "auto-retry"
}
# jp_gate_remind <rk> <issue> <repo dir> — step 1b, local state only: a run parked with a "waiting on JP" alert for
# JP_GATE_REMIND_SECS (counted from the newer of .held and the alert) gets ONE #engineering reminder per hold. The stamp
# orch-<rk>.jp-reminded counts for the hold it is newer than. Skipped while this host's asks.tsv has an open ask for the same
# repo and issue (pm-slack's DM sweep reminds that one). A failed post is stamped "failed" and retried one throttle window later.
jp_gate_remind() {
  local rk=$1 issue=$2 repo=$3 af="$PIPE/orch-$1.alert" st="$PIPE/orch-$1.jp-reminded" now since a s slug reason
  grep -q 'waiting on JP' "$af" 2>/dev/null || return 0
  now=$(date +%s); since=$(file_mtime "$PIPE/orch-$rk.held"); a=$(file_mtime "$af")
  [ -n "$since" ] && [ -n "$a" ] || return 0
  [ "$a" -gt "$since" ] && since=$a
  [ $(( now - since )) -ge "${JP_GATE_REMIND_SECS:-86400}" ] || return 0
  s=$(file_mtime "$st")
  if [ -n "$s" ] && [ "$s" -ge "$since" ]; then
    grep -q '^failed' "$st" 2>/dev/null && [ $(( now - s )) -ge "$AUTORETRY_THROTTLE_SECS" ] || return 0
  fi
  slug=$(repo_slug "$repo")
  awk -F'\t' -v r="$slug" -v i="$issue" '$1 == r && $2 == i && $6 == "open" {f = 1} END {exit !f}' "$PIPE/pm-slack/asks.tsv" 2>/dev/null && return 0
  reason=$(head -1 "$af"); reason=${reason#*waiting on JP — }; reason=${reason%%; relaunch*}
  if notify_engineering "$issue" ":hand:" "Reminder — still waiting on you ($(( (now - since) / 86400 ))d): $reason" "$slug"; then
    echo sent > "$st"
  else
    echo failed > "$st"
    slog "[jp-gate-remind] #$issue — reminder post failed, retried later; $(sw_tags supervisor/jp-gate-remind)"
  fi
}
# --- A held ticket JP answered is relaunched by itself (#780) -----------------------------------------------------------------------
# Ten tickets sat answered but not relaunched until someone did it by hand. answered_relaunch runs in the step-1b held loop, before the
# auto-retry gates: held_answer (hooks/pipeline-markers.sh, the one detector, also behind the status page's answered_at) reads the
# ticket's comments through issue_info_rest (cache-served for a synced repo: an unchanged held ticket costs no call). An answer relaunches
# the run exactly like the other resumes: a queue entry, which step 2's do_launch turns into claim + settle + launch when a slot and
# memory allow (a busy slot leaves it queued, which the status page counts as owned). Loop guard: orch-<rk>.answered holds the last answer
# comment id acted on; one relaunch per answer id, so a run that parks again on the same gate waits for a NEW answer.
#   orch-<rk>.answered_at   createdAt of an answer found but not yet relaunched (the status page's "pending within grace" clock)
#   orch-<rk>.answer-check  throttle stamp for a repo this process has not synced (a synced repo is read every tick, for free)
ANSWERED_CHECK_SECS=${ANSWERED_CHECK_SECS:-300}
# answered_dispatch_ok <slug> <issue> <labels, one per line> — the step-5 rules for a ticket this host may start: a goal whose lead is
# live here, queued, or confined to the other host owns its tickets (the lead resumes them); SHARED_DISPATCH_ENABLED=0 keeps only
# user-feedback tickets and the slot goal's spread list.
answered_dispatch_ok() {
  local slug=$1 issue=$2 labels=$3 g
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    printf '%s\n' "$labels" | grep -qixF -- "$g" && return 1
  done <<EOF_GOALS
$( { goal_live_labels; goal_queued_labels; goal_foreign_labels; } 2>/dev/null )
EOF_GOALS
  if [ "${SHARED_DISPATCH_ENABLED:-1}" != 1 ]; then
    printf '%s\n' "$labels" | grep -qixF -- "$LABEL_FEEDBACK" && return 0
    goal_slot_spread_nums "$slug" 2>/dev/null | jq -e --argjson n "$issue" 'any(.[]; . == $n)' >/dev/null 2>&1 && return 0
    return 1
  fi
  return 0
}
# #796: a failed issue read for a held run is remembered (orch-<rk>.read-fail-<check>) so neither the answered check nor the auto-retry check
# repeats its failing call for HELD_READ_FAIL_TTL_SECS (default 5 min).
held_read_recent_fail() {  # <rk> <check: answered|auto-retry> — 0 while this check's last failed read of the run is younger than the TTL
  local t; t=$(file_mtime "$PIPE/orch-$1.read-fail-$2")
  [ -n "$t" ] && [ $(( $(date +%s) - t )) -lt "${HELD_READ_FAIL_TTL_SECS:-300}" ]
}
# answered_relaunch <rk> <issue> <repo dir> — 0 when the run was relaunched this call (the caller skips the auto-retry path), else 1.
answered_relaunch() {
  local rk=$1 issue=$2 repo=$3 slug info ans id marker created guard last now qf labels why
  [ "${ANSWERED_RELAUNCH_ENABLED:-1}" = 1 ] || return 1
  [ -f "$PIPE/orch-$rk.startgate" ] && return 1                           # a start-gate hold resumes on its own dependency check
  held_by_loopcap "$rk" "$issue" && return 1                              # the loop-cap resume owns its own delegated-decision rule
  qf="$QUEUE/orch-$rk.json"; [ -e "$qf" ] && return 1                     # already queued
  if [ -f "$PIPE/orch-$rk.pid" ] && kill -0 "$(cat "$PIPE/orch-$rk.pid" 2>/dev/null)" 2>/dev/null; then return 1; fi   # a live run owns it
  slug=$(repo_slug "$repo")
  now=$(date +%s)
  if ! { [ "${GH_BUDGET_ENABLED:-0}" = 1 ] && type _gh_since_synced >/dev/null 2>&1 && [ -n "$slug" ] && _gh_since_synced "$slug"; }; then
    last=$(file_mtime "$PIPE/orch-$rk.answer-check")
    [ -z "$last" ] || [ $(( now - last )) -ge "$ANSWERED_CHECK_SECS" ] || return 1
    touch "$PIPE/orch-$rk.answer-check" 2>/dev/null || true
  fi
  held_read_recent_fail "$rk" answered && return 1
  info=$(issue_info_rest "$repo" "$issue") || {
    touch "$PIPE/orch-$rk.read-fail-answered" 2>/dev/null || true
    slog "[answered] ${slug:-$repo}#$issue — issue read failed: ${info:-no error text}; $(sw_tags supervisor/answered)"
    autoretry_alert "$issue" "issue read" answered; return 1; }
  [ "$(printf '%s' "$info" | jq -r '.state // empty' 2>/dev/null)" = "OPEN" ] || return 1
  ans=$(held_answer "$info") || { rm -f "$PIPE/orch-$rk.answered_at"; return 1; }
  IFS=$'\t' read -r id marker created <<EOF_ANS
$ans
EOF_ANS
  guard=$(tr -dc '0-9' 2>/dev/null < "$PIPE/orch-$rk.answered"); guard=${guard:-0}
  [ "$id" -gt "$guard" ] || return 1                                      # this answer was already acted on
  case "$created" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) printf '%s\n' "$created" > "$PIPE/orch-$rk.answered_at" ;; esac
  # the stops that already end a run on purpose: too many restarts without progress (escalate), or the counters at their ceiling
  why=""
  grep -q 'manual relaunch after investigation' "$PIPE/orch-$rk.alert" 2>/dev/null && why="escalated after repeated restarts"
  if [ -z "$why" ] && [ -f "$PIPE/orch-$rk.restarts" ]; then
    why=$(python3 - "$PIPE/orch-$rk.restarts" "$MAX_NO_PROGRESS" "$MAX_TOTAL" <<'PY' 2>/dev/null
import json, sys
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
if d.get('count', 0) >= int(sys.argv[2]) or d.get('total', 0) >= int(sys.argv[3]): print('restart limit reached')
PY
)
  fi
  if [ -n "$why" ]; then
    [ "$(cat "$PIPE/orch-$rk.answered-skip" 2>/dev/null)" = "$id" ] || { echo "$id" > "$PIPE/orch-$rk.answered-skip"; slog "[answered] ${slug:-$repo}#$issue — answer $id not relaunched: $why"; }
    return 1
  fi
  labels=$(gh api "repos/$slug/issues/$issue" 2>/dev/null </dev/null | jq -r '.labels[]?.name' 2>/dev/null) || labels=""
  if ! answered_dispatch_ok "$slug" "$issue" "$labels"; then
    [ "$(cat "$PIPE/orch-$rk.answered-skip" 2>/dev/null)" = "$id" ] || { echo "$id" > "$PIPE/orch-$rk.answered-skip"; slog "[answered] ${slug:-$repo}#$issue — answer $id not relaunched here: its goal lead or SHARED_DISPATCH_ENABLED=0 owns the launch"; }
    return 1
  fi
  if ! queue_write "$qf" "$issue" "$repo" "$(cat "$PIPE/orch-$rk.extra" 2>/dev/null)" 0 queued; then
    slog "[answered] ${slug:-$repo}#$issue — relaunch after $marker $id failed: queue entry not written; $(sw_tags supervisor/answered)"
    autoretry_alert "$issue" "queue write" answered
    return 1
  fi
  echo "$id" > "$PIPE/orch-$rk.answered"
  rm -f "$PIPE/orch-$rk.held" "$PIPE/orch-$rk.alert" "$PIPE/orch-$rk.answered_at" "$PIPE/orch-$rk.answered-skip"
  slog "[answered] ${slug:-$repo}#$issue — relaunched after $marker $id"
  report_status_async "answered"
  return 0
}
# --- Main tick ---

# #837: can this host run agents at all? Every tick, ahead of the GitHub quota gate below (it makes no GitHub call).
agents_down_check

# GitHub API budget (gh-budget.sh): one quota line per tick (times in Europe/Madrid) and the tier flags the steps
# below consult. Core (REST) at 0 = nothing can be read or written until the reset, so the tick ends quietly instead of
# failing hundreds of calls (2026-10-29..11-03: 550-2753 "API rate limit exceeded" lines a day).
if [ "$GH_BUDGET_ENABLED" = 1 ]; then
  slog "$(gh_quota_line)"
  gh_tick_mark   # #773 AC8: the per-tick call counter, summarised at the end of the tick
  gh_scope_check   # before the quota gate below: the rate_limit read is free, so an exhausted tick still alerts
  if ! gh_tier_allows essential; then
    slog "[gh-quota] REST quota exhausted — no GitHub work this tick, resuming after the reset"
    exit 0
  fi
fi
gh_class essential
# #637: per-repo incremental sync replaces the old blanket gh_cache_clear here — one issues?since=<last read> list
# call per in-scope repo tells us which tickets changed; everything else is served from the previous tick's cached
# per-ticket reads (issue_info_rest, latest_marker, goal-lib's comments fetches) instead of re-fetching unconditionally.
# #773: with WEBHOOK_EVENTS_ENABLED=1, pull (Mac) and apply the event queue to that cache first; gh_since_sync then makes no API call
# for a repo whose fallback poll is not due. A no-op (and gh_since_sync unchanged) when the kill switch is off.
type webhook_tick_prepare >/dev/null 2>&1 && webhook_tick_prepare
while IFS= read -r _sw_repo; do
  [ -n "$_sw_repo" ] && gh_since_sync "$_sw_repo"
done <<< "$(sw_repo_list)"
T_NORMAL=1; gh_tier_allows normal || T_NORMAL=0       # below GH_QUOTA_ESSENTIAL_BELOW: only restarts and already-queued launches
T_OPT=1; gh_tier_allows optional || T_OPT=0           # below GH_QUOTA_OPTIONAL_BELOW: no optional work
[ "$T_NORMAL" = 1 ] && [ "$T_OPT" = 1 ] || slog "[gh-quota] reduced tier: normal=$T_NORMAL optional=$T_OPT"

launched=0
tick_mark since-sync

# 3d. Goal step (#195) runs FIRST (#796): it is cheap, throttled to GOAL_SYNC_SECS inside, and feeds the status page's goal data
# (goalqueue.json), so a slow stage below (step 1 took 12+ min on 2026-11-19) must never delay it. Same gate and gh class as before
# (steps 3-5 are `if T_NORMAL`, class normal); goal pids are coordinators: not in count_running, never set `launched`.
if [ "$T_NORMAL" = 1 ]; then
  gh_class normal
  goal_step
  gh_class essential
fi
tick_mark goal-step

# 0. One-time legacy migration (#318): orch-<N>.* sets whose .repo names a known checkout move to orch-<run_key>.*
migrate_legacy_runs

# 0b. Worktree sweep (every 30 min): cleanup_finished_worktree only clears issue-<N>-* worktrees on ticket-terminal
# events, so ad hoc release/promo/review worktrees pile up — sweep DISPATCH_REPOS for merged, clean-enough ones.
# #796: it takes minutes (a gh call per worktree), so it runs as a background job with its own lock and time budget
# (WORKTREE_SWEEP_BUDGET_SECS) and never delays the tick. The 30-min stamp is written at launch.
WORKTREE_SWEEP_INTERVAL_SECS=1800
_wts_last="$PIPE/worktree-sweep.last"
_wts_lock="$PIPE/worktree-sweep.lockdir"
worktree_sweep_bg() {
  local old_pid
  if ! mkdir "$_wts_lock" 2>/dev/null; then
    old_pid=$(cat "$_wts_lock/pid" 2>/dev/null)
    # a live sweep younger than its budget (+ slack) owns the lock; a dead or overrun one is reclaimed
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null && [ -z "$(find "$_wts_lock" -maxdepth 0 -mmin +$(( WORKTREE_SWEEP_BUDGET_SECS / 60 + 5 )) 2>/dev/null)" ]; then
      slog "[worktree-sweep] previous sweep still running (pid $old_pid); not starting another"
      return 0
    fi
    rm -rf "$_wts_lock"; mkdir "$_wts_lock" 2>/dev/null || return 0
  fi
  date +%s > "$_wts_last"
  (
    trap - EXIT USR1
    WORKTREE_SWEEP_DEADLINE=$(( $(date +%s) + WORKTREE_SWEEP_BUDGET_SECS ))
    GH_CLASS=optional sweep_stale_worktrees
    slog "[worktree-sweep] background pass finished"
    rm -rf "$_wts_lock"
  ) >/dev/null 2>&1 9>&- &
  echo $! > "$_wts_lock/pid" 2>/dev/null   # a pass that already finished removed the lock dir: nothing to record
}
_wts_prev=$(cat "$_wts_last" 2>/dev/null) || _wts_prev=
case "$_wts_prev" in ''|*[!0-9]*) _wts_prev=0 ;; esac   # missing/empty/corrupt stamp: treat as never run, don't let arithmetic choke on it
if [ "$T_OPT" = 1 ] && [ $(( $(date +%s) - _wts_prev )) -ge "$WORKTREE_SWEEP_INTERVAL_SECS" ]; then
  worktree_sweep_bg
fi
unset _wts_prev
tick_mark housekeeping-launch

keep_awake   # Mac: hold the machine awake while runs exist (stall cause A)

# 1. Check each recorded orchestrator
# One process-table scan for the whole loop (#624): _rs_live_stage / _rs_live_stage_proc replay run-state.sh's cache
# (#598) instead of scanning once per recorded pid file. Cleared after the loop so later steps scan fresh.
_ps_out=$(_rs_ps_scan; echo "rc=$?"); _ps_rc=${_ps_out##*rc=}
_RS_PS_CACHE=$(printf '%s' "${_ps_out%rc=*}"); _RS_PS_CACHED=1
if [ "$_ps_rc" != 0 ]; then   # failed scan: same as an empty table (no live stage), but surfaced, not silent
  slog "[ps-scan-failed] step 1 process-table scan exited rc=$_ps_rc; live stages unknown this tick"
  autoretry_alert step-1 "process scan rc=$_ps_rc" ps-scan
fi
unset _ps_out _ps_rc
dead_direct=""
for f in "$PIPE"/orch-*.pid; do
  [ -e "$f" ] || break
  rk=$(basename "$f" .pid); rk=${rk#orch-}; issue=${rk##*-}   # <owner>_<repo>-<N>; an unmigrated legacy bare <N> reads as is
  pid=$(cat "$f")
  repo=$(repo_dir_current "$(cat "$PIPE/orch-$rk.repo" 2>/dev/null || echo "")")   # #792: old checkout dir names map to the renamed sibling
  [ -z "$repo" ] && continue

  # Skip if alive
  kill -0 "$pid" 2>/dev/null && continue
  # #178 begin
  # The orchestrator exits by design at a stage's time cap while the stage keeps running (#178). It is a cap exit
  # only when ALL hold: exit code 0, the stage process is alive, and runs.jsonl has a terminal row for this
  # repo+issue written after this launch with next_action "supervisor relaunch picks up result" (the row the
  # orchestrator writes at the cap). Then wait like for a live orchestrator: no count, no requeue, no relaunch.
  # Anything else (silent exit 0, non-zero exit, no stage, unreadable process table) is counted as before.
  live_stage=$(_rs_live_stage "$issue" 0 2>/dev/null)
  [ -n "$live_stage" ] && slog "[stage-wait] #$issue — live_stage=$live_stage $(_rs_live_stage_proc "$issue" 2>/dev/null)"
  if [ -n "$live_stage" ] && [ "$(cat "$PIPE/orch-$rk.exit" 2>/dev/null)" = 0 ] && cap_exit_row "$repo" "$issue" "$rk"; then
    [ -f "$PIPE/orch-$rk.cap-exit" ] || slog "[stage-wait] #$issue — orchestrator exited at a stage cap, stage $live_stage still running; deferring"
    touch "$PIPE/orch-$rk.cap-exit" 2>/dev/null || true
    continue
  fi
  # A live stage that is not a cap exit (silent exit 0, crash) clears any stale signal; a gone stage keeps the
  # signal a prior deferral wrote, for the relaunch to consume.
  [ -n "$live_stage" ] && rm -f "$PIPE/orch-$rk.cap-exit"
  # #178 end

  # First tick that sees a launched run gone: one run_exit row (runs without a run-id predate #138 and log nothing)
  if [ -f "$PIPE/orch-$rk.run-id" ] && [ ! -f "$PIPE/orch-$rk.exit-logged" ]; then
    log_run_exit "$repo" "$issue" "$rk"
  fi

  # Skip if tombstoned
  [ -f "$PIPE/orch-$rk.stopped" ] && continue
  [ -f "$PIPE/orch-$rk.held" ] && continue
  [ -f "$PIPE/orch-$rk.done" ] && continue
  # #882: a dead run of a direct-route repo is never restarted: no queue entry, no restart count, no escalation comment.
  if direct_route_repo "$(repo_slug "$repo")"; then dead_direct="$dead_direct #$issue"; continue; fi

  # Check if terminal
  if issue_is_closed "$repo" "$issue"; then
    touch "$PIPE/orch-$rk.done"
    slog "[done] #$issue — issue closed"
    cleanup_finished_worktree "$repo" "$issue"
    continue
  fi

  marker=$(latest_marker "$repo" "$issue")
  decision=""
  case "$marker" in *$'\n'*) decision=${marker#*$'\n'}; marker=${marker%%$'\n'*} ;; esac   # line 2 = [delivery-lead] (or legacy [project-manager]) marker after the gate marker
  case "$(terminal_kind "$marker" "$issue" "$decision" "$repo")" in
    done)
      touch "$PIPE/orch-$rk.done"
      slog "[done] #$issue — terminal marker: $marker"
      done_text="Deployed"; case "$marker" in *"] SPLIT"*) done_text="Split into sub-issues" ;; esac
      case "$marker" in *"] REJECTED"*) done_text="Rejected" ;; esac
      cleanup_finished_worktree "$repo" "$issue"
      notify_engineering "$issue" ":white_check_mark:" "$done_text" "$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")"
      continue ;;
    gate)
      # Human gate (mockups, infra go, BLOCKED with no delegated decision after it): park it; JP relaunches (or re-adds
      # agent-go) after acting. $marker is the gate marker, never a [delivery-lead] (or legacy [project-manager]) one. A run that is already .held is
      # skipped above and stays held — held runs are not polled; the delivery lead relaunches with launcher.sh,
      # which clears .held (claude-agents#59).
      # #306: a run auto-retry (step 1b) re-queued keeps its queue entry for the drain; re-holding it here would swallow the retry.
      if [ -f "$QUEUE/orch-$rk.json" ]; then
        slog "[queue-wait] #$issue — gate marker but already queued for relaunch, leaving the queue entry"
        continue
      fi
      touch_held "$PIPE/orch-$rk.held"
      rm -f "$QUEUE/orch-$rk.json"
      gate_reason=$(echo "$marker" | sed 's/\*\*\[[^]]*\]\*\* *//; s/^ *//; s/ *$//')
      [ -z "$gate_reason" ] && gate_reason="$marker"
      # #271: a BLOCKED whose class auto-retry clears is parked, not waiting on JP. Read failure -> today's text.
      gate_cls=""
      case "$marker" in *"] BLOCKED"*) gate_cls=$(blocked_class_of "$(cd "$repo" && gh issue view "$issue" --json comments 2>/dev/null </dev/null)") ;; esac
      case "|$(autoretry_classes)|" in *"|$gate_cls|"*) ;; *) gate_cls="" ;; esac
      # Park only while retries remain; once the cap is spent auto-retry stops and JP must act.
      gate_n=$(tr -dc '0-9' 2>/dev/null < "$PIPE/orch-$rk.autoretry")
      [ "${gate_n:-0}" -lt "${AUTORETRY_MAX:-3}" ] || gate_cls=""
      if [ -n "$gate_cls" ]; then
        printf '%s Pipeline #%s parked, auto-retry (%s) — %s\n' "$(date -u +%FT%TZ)" "$issue" "$gate_cls" "$marker" > "$PIPE/orch-$rk.alert"
        slog "[held] #$issue — parked for auto-retry ($gate_cls): $marker"
        report_status_async "held"
        notify_engineering "$issue" ":hourglass:" "Parked, auto-retry ($gate_cls) — $gate_reason" "$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")"
      else
        printf '%s Pipeline #%s waiting on JP — %s; relaunch (or re-add %s) after acting\n' "$(date -u +%FT%TZ)" "$issue" "$marker" "$LABEL_GO" > "$PIPE/orch-$rk.alert"
        slog "[held] #$issue — waiting on JP: $marker"
        report_status_async "held"   # event push: run held/gate (design #10 §4.4)
        notify_engineering "$issue" ":hand:" "Waiting on you — $gate_reason" "$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")"
      fi
      continue ;;
    grace) continue ;;
  esac

  # How this run ended (written by log_run_exit; absent for runs launched before #138)
  exit_class=""; exit_lk=""
  [ -f "$PIPE/orch-$rk.exit-class" ] && read -r exit_class exit_lk < "$PIPE/orch-$rk.exit-class"
  [ "$exit_lk" = "-" ] && exit_lk=""

  restarts_file="$PIPE/orch-$rk.restarts"
  exit_code=$(cat "$PIPE/orch-$rk.exit" 2>/dev/null || echo "?")

  if [ "$exit_class" = rate_limited ] && [ "$exit_lk" = monthly_spend ]; then
    # Restarting cannot fix it and clearing it means spending money: park like a human gate. Counters untouched.
    run_owner_repo=$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")
    python3 - "$restarts_file" "$(date -u +%FT%TZ)" "$exit_code" "$marker" "$exit_class" "$exit_lk" <<'PY' 2>/dev/null
import json, sys
path, ts, ex, marker, cls, lk = sys.argv[1:7]
try: d = json.load(open(path))
except Exception: d = {'count': 0, 'total': 0, 'last_marker': '', 'history': []}
d.setdefault('history', []).append({'ts': ts, 'exit': ex, 'marker': marker, 'transient': False, 'run_secs': 0, 'class': cls, 'limit_kind': lk or None})
json.dump(d, open(path, 'w'))
PY
    touch_held "$PIPE/orch-$rk.held"
    rm -f "$QUEUE/orch-$rk.json"
    printf '%s Pipeline #%s waiting on JP — monthly spend limit reached; relaunch after credits or a model switch\n' "$(date -u +%FT%TZ)" "$issue" > "$PIPE/orch-$rk.alert"
    slog "[held] #$issue — monthly spend limit: needs JP"
    report_status_async "held"
    notify_engineering "$issue" ":hand:" "Waiting on you — monthly spend limit reached" "$run_owner_repo"
    continue
  fi

  # Already queued — nothing ended this tick: don't count it, don't overwrite its not_before
  if [ -f "$QUEUE/orch-$rk.json" ]; then
    slog "[queue-wait] #$issue — already queued, skipping re-enqueue"
    continue
  fi

  if [ "$exit_class" = rate_limited ]; then
    # Weekly / unrecognised limit: wait, don't count (never trips the "stalled" escalation)
    python3 - "$restarts_file" "$(date -u +%FT%TZ)" "$exit_code" "$marker" "$exit_class" "$exit_lk" <<'PY' 2>/dev/null
import json, sys
path, ts, ex, marker, cls, lk = sys.argv[1:7]
try: d = json.load(open(path))
except Exception: d = {'count': 0, 'total': 0, 'last_marker': '', 'history': []}
d.setdefault('history', []).append({'ts': ts, 'exit': ex, 'marker': marker, 'transient': False, 'run_secs': 0, 'class': cls, 'limit_kind': lk or None})
json.dump(d, open(path, 'w'))
PY
    extra=$(cat "$PIPE/orch-$rk.extra" 2>/dev/null || echo "")
    not_before=$(( $(date +%s) + RATE_LIMIT_BACKOFF_SECS ))
    if queue_write "$QUEUE/orch-$rk.json" "$issue" "$repo" "$extra" "$not_before"; then
      slog "[rate-limited] #$issue limit=$exit_lk backoff=${RATE_LIMIT_BACKOFF_SECS}s"
    else
      slog "[queue-write-failed] #$issue — rate-limited entry not saved (disk full?); will re-enqueue next tick"
      notify_engineering "$issue" ":warning:" "queue write failed — rate-limited entry not saved (disk full?); retrying next tick" "$repo"
    fi
    report_status_async "queue-restart"
    continue
  fi

  # Non-terminal exit — potential restart
  [ "$launched" -ge 1 ] && continue  # one launch per tick
  extra=$(cat "$PIPE/orch-$rk.extra" 2>/dev/null || echo "")

  # Detect transient exit: use per-launch timestamp (.launched-at), not the original .start
  # .start is preserved across restarts (used by BLOCKED grace window); .launched-at tracks this launch only
  # The run ended when .exit was written, not when this tick handles it (#753, same rule as log_run_exit);
  # "now" only when there is no .exit (killed run).
  run_duration=0
  run_base="$PIPE/orch-$rk.launched-at"
  [ -f "$run_base" ] || run_base="$PIPE/orch-$rk.start"
  if [ -f "$run_base" ]; then
    run_end=""
    [ -f "$PIPE/orch-$rk.exit" ] && run_end=$(file_mtime "$PIPE/orch-$rk.exit")
    [ -n "$run_end" ] || run_end=$(date +%s)
    run_duration=$(( run_end - $(to_epoch "$(cat "$run_base")") ))
    [ "$run_duration" -ge 0 ] || run_duration=0
  fi
  transient=false
  [ "$run_duration" -lt "$MIN_RUN_SECS" ] && transient=true

  # Deliberate stop: the run that just ended logged a validate fail of a deliberate-stop stage (start-gate, closed PR, refused delegated decision, loop cap).
  # A restart cannot heal it — hold instead of looping to MAX_TOTAL. Other stages (concurrency-gate, ...) still restart.
  # "This run" = ts >= .launched-at. One list of stage values: structural (claude-agents#92), delegated-decision, loop-cap (#88), hand-to-jp (#129).
  since=$(cat "$PIPE/orch-$rk.launched-at" 2>/dev/null || cat "$PIPE/orch-$rk.start" 2>/dev/null)   # this launch's start (no GNU date -d: BSD date lacks it)
  found_stage=""
  if [ -n "$since" ] && [ -f "$HOME/.claude/pipeline/runs.jsonl" ]; then
    found_stage=$(python3 - "$HOME/.claude/pipeline/runs.jsonl" "$issue" "$since" <<'PY' 2>/dev/null
import json, sys
path, issue, since = sys.argv[1], int(sys.argv[2]), sys.argv[3]
for line in open(path):
    try: r = json.loads(line)
    except ValueError: continue
    if (r.get("issue") == issue and r.get("event") == "validate" and r.get("result") == "fail"
            and r.get("stage") in ("structural", "delegated-decision", "loop-cap", "hand-to-jp") and str(r.get("ts", "")) >= since):
        print(r.get("stage"))
        break
PY
)
  fi
  if [ -n "$found_stage" ]; then
    touch_held "$PIPE/orch-$rk.held"
    case "$found_stage" in
      loop-cap) hold_reason="loop-cap stop" ;;
      delegated-decision) hold_reason="refused delegated decision" ;;
      hand-to-jp) hold_reason="hand-to-jp: PR passed review, waiting on JP's merge" ;;
      *) hold_reason="structural stop (start-gate / closed PR)" ;;
    esac
    # #677: a structural stop on an unmet start-gate is re-checked by step 1b and resumes by itself
    sg_refs=""; [ "$found_stage" = structural ] && sg_refs=$(startgate_hold "$repo" "$issue" "$rk")
    if [ -n "$sg_refs" ]; then slog "[held] #$issue — start-gate: waits on $sg_refs, resumes when shipped"
    else slog "[held] #$issue — $hold_reason, needs a relaunch after it is resolved"; fi
    if [ "$found_stage" = "hand-to-jp" ]; then   # route supervisor/hold/hand-to-jp; payload = issue number + stage only
      notify_engineering "$issue" ":hand:" "Waiting on you — hand-to-jp, PR passed review (route supervisor/hold/hand-to-jp)" \
        "$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")"
    fi
    report_status_async "held"
    continue
  fi

  # Load or init restart state
  if [ -f "$restarts_file" ]; then
    count=$(python3 -c "import json; print(json.load(open('$restarts_file')).get('count',0))" 2>/dev/null || echo 0)
    total=$(python3 -c "import json; print(json.load(open('$restarts_file')).get('total',0))" 2>/dev/null || echo 0)
    last_marker=$(python3 -c "import json; print(json.load(open('$restarts_file')).get('last_marker',''))" 2>/dev/null || echo "")
  else
    count=0; total=0; last_marker=""
  fi

  # A failed marker read ("?") is not evidence of anything: not progress, not no-progress (#387).
  marker_unknown=false; [ "$marker" = "?" ] && marker_unknown=true
  if $marker_unknown; then
    marker=$last_marker   # never store "?" as last_marker
  elif [ "$marker" != "$last_marker" ] && [ -n "$last_marker" ]; then   # marker progressed (reset no-progress counter)
    count=0
    total=0
    slog "[progress] #$issue marker advanced: $last_marker -> $marker"
  fi

  # #178 begin
  # A cap exit (the deferral signal is set, exit 0, and the orchestrator's own terminal row for this launch) is the
  # orchestrator waiting by design: it increments neither count nor total, now that its stage has ended too.
  cap_exit_now=false
  if [ -f "$PIPE/orch-$rk.cap-exit" ] && [ "$exit_code" = 0 ] && cap_exit_row "$repo" "$issue" "$rk"; then
    cap_exit_now=true
    slog "[cap-exit] #$issue — stage ended after a cap exit; relaunching without counting"
  fi
  # #178 end

  if ! $cap_exit_now; then
    total=$((total + 1))
    if $transient; then
      slog "[transient] #$issue ran ${run_duration}s (<${MIN_RUN_SECS}s) — treating as transient"
    elif $marker_unknown; then
      slog "[marker] #$issue — marker unreadable; exit not counted as no-progress (total=$total)"
    else
      count=$((count + 1))
    fi
  fi

  # One ceiling for every exit, fast or slow
  should_escalate=false
  if [ "$count" -ge "$MAX_NO_PROGRESS" ] || [ "$total" -ge "$MAX_TOTAL" ]; then
    should_escalate=true
  fi

  restarts_prev=$(cat "$restarts_file" 2>/dev/null || true)   # #539: restored if the re-enqueue write fails, so one exit is never counted twice
  python3 -c "
import json
try: d = json.load(open('$restarts_file'))
except: d = {'count':0,'total':0,'last_marker':'','history':[]}
d['history'].append({'ts':'$(date -u +%FT%TZ)','exit':'$exit_code','marker':'''$marker''','transient':$($transient && echo True || echo False),'run_secs':$run_duration,'class':$([ -n "$exit_class" ] && echo "'$exit_class'" || echo None),'limit_kind':$([ -n "$exit_lk" ] && echo "'$exit_lk'" || echo None)})
d['count']=$count; d['total']=$total; d['last_marker']='''$marker'''
json.dump(d, open('$restarts_file','w'))
" 2>/dev/null

  if $should_escalate; then
    escalate "$repo" "$issue" "$restarts_file" "$rk"
    continue
  fi

  # Calculate backoff — transient exits use longer backoff
  if $cap_exit_now; then
    backoff_val=${BACKOFF[0]}
  elif $transient; then
    idx=$((total - 1))
    [ "$idx" -ge "${#TRANSIENT_BACKOFF[@]}" ] && idx=$(( ${#TRANSIENT_BACKOFF[@]} - 1 ))
    backoff_val=${TRANSIENT_BACKOFF[$idx]}
  else
    idx=$((count - 1))
    [ "$idx" -lt 0 ] && idx=0
    [ "$idx" -ge "${#BACKOFF[@]}" ] && idx=$(( ${#BACKOFF[@]} - 1 ))
    backoff_val=${BACKOFF[$idx]}
  fi
  not_before=$(( $(date +%s) + backoff_val ))

  # Enqueue with backoff
  if queue_write "$QUEUE/orch-$rk.json" "$issue" "$repo" "$extra" "$not_before"; then
    slog "[queue-restart] #$issue exit=$exit_code marker='$marker' transient=$transient run=${run_duration}s count=$count/$MAX_NO_PROGRESS total=$total backoff=${backoff_val}s"
  else
    slog "[queue-write-failed] #$issue — restart entry not saved (disk full?); will re-enqueue next tick"
    notify_engineering "$issue" ":warning:" "queue write failed — restart entry not saved (disk full?); retrying next tick" "$repo"
    if [ -n "$restarts_prev" ]; then printf '%s' "$restarts_prev" > "$restarts_file"; else rm -f "$restarts_file"; fi
    continue
  fi
  report_status_async "queue-restart"   # event push: run exited -> requeued (design #10 §4.4)
done
_RS_PS_CACHED=0; _RS_PS_CACHE=""   # step 1 scan done (#624): later steps scan fresh
# #882: one line per tick for the dead direct-route runs skipped above (no throttle state); `launcher.sh stop <N>` clears one.
[ -z "$dead_direct" ] || slog "[dead-skip] dead run(s) of direct-route repos skipped, never restarted by the supervisor:$dead_direct"

tick_mark step1-restarts
# 1b. Auto-retry (#250): a .held run whose latest gate is a BLOCKED of a machine-clearable class
# (autoretry_classes in hooks/pipeline-markers.sh) is requeued once the cause has cleared. At most
# AUTORETRY_MAX per run, one cause-check per AUTORETRY_THROTTLE_SECS per run. Never touches JP gates
# (needs_jp, unparsable class, other, unsupported_project, AWAITING GO, EFFORT, MOCKUPS, spend hold).
# #677, same pass over the .held files: a run held on a start-gate (orch-<rk>.startgate) is relaunched once its dependencies
# are closed or shipped (startgate_resume), and a run waiting on JP for JP_GATE_REMIND_SECS is reminded once (jp_gate_remind).
AUTORETRY_MAX=3
AUTORETRY_THROTTLE_SECS=1800



# autoretry_cleared <repo> <issue> <class> <issue json> — 0 cleared, 1 not cleared, 2 error (reason in AR_ERR),
# 3 never clearing: ci_infra_gate classified a real (non-infra) failure (#484) — the caller hands off to "waiting on JP".
autoretry_cleared() {
  local repo=$1 issue=$2 cls=$3 info=$4 prs pr mergeable dep rc deps
  AR_ERR=""
  case "$cls" in
    dependency)
      # #573: only the first ref right after "Depends on" / "gated on" is the gate (PR numbers / "overlaps #N" later on the line are not);
      # cleared = issue CLOSED or MERGED, or a merged issue-<N>- PR (the #439 lookup). owner/repo#N is read in that repo.
      deps=$(printf '%s' "$info" | jq -r '.body // ""' | grep -iE '(depends on|gated on)[[:space:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' \
        | while IFS= read -r line; do printf '%s\n' "$line" | grep -ioE '(depends on|gated on)[[:space:]]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' | head -n1 | grep -oE '([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' | head -n1; done)
      [ -n "$deps" ] || return 1
      for dep in $deps; do
        local drepo=() dnum=${dep##*#} dstate
        [ "${dep%%#*}" != "" ] && drepo=(-R "${dep%%#*}")
        dstate=$(cd "$repo" && gh issue view "$dnum" ${drepo[@]+"${drepo[@]}"} --json state --jq .state 2>/dev/null </dev/null) \
          || { AR_ERR="dependency read $dep"; return 2; }
        case "$dstate" in CLOSED|MERGED) continue ;; esac
        prs=$(cd "$repo" && GH_NOCACHE=1 gh pr list ${drepo[@]+"${drepo[@]}"} --state merged --limit 100 --json number,headRefName 2>/dev/null </dev/null) \
          || { AR_ERR="dependency pr list $dep"; return 2; }
        printf '%s' "$prs" | jq -e --arg p "issue-$dnum-" '[.[] | select(.headRefName | startswith($p))] | length > 0' >/dev/null 2>&1 || return 1
      done
      return 0 ;;
    ci_*|merge_conflict)
      prs=$(cd "$repo" && GH_NOCACHE=1 gh pr list --state open --limit 100 --json number,headRefName,mergeable 2>/dev/null </dev/null) \
        || { AR_ERR="pr list"; return 2; }
      pr=$(printf '%s' "$prs" | jq -r --arg p "issue-$issue-" '[.[] | select(.headRefName | startswith($p))][0] // empty | "\(.number) \(.mergeable)"' 2>/dev/null) \
        || { AR_ERR="pr list parse"; return 2; }
      if [ -z "$pr" ] && [ "$cls" != merge_conflict ]; then
        # #439: a ci_* stop can come after the merge (deployer waiting on the staging deploy); the open-PR list is then
        # empty forever. A merged issue-N- PR means the cause is gone: relaunch (still capped by AUTORETRY_MAX).
        prs=$(cd "$repo" && GH_NOCACHE=1 gh pr list --state merged --limit 100 --json number,headRefName 2>/dev/null </dev/null) \
          || { AR_ERR="pr list merged"; return 2; }
        printf '%s' "$prs" | jq -e --arg p "issue-$issue-" '[.[] | select(.headRefName | startswith($p))] | length > 0' >/dev/null 2>&1 && return 0
      fi
      [ -n "$pr" ] || return 1
      mergeable=${pr#* }; pr=${pr%% *}
      if [ "$cls" = merge_conflict ]; then
        # #590: only a literal MERGEABLE clears; UNKNOWN (GitHub still recomputing) / empty is re-checked next tick
        slog "autoretry merge_conflict pr=$pr mergeable=$mergeable"
        [ "$mergeable" = "MERGEABLE" ]; return $?
      fi
      (cd "$repo" && gh pr checks "$pr" >/dev/null 2>&1 </dev/null); rc=$?
      case "$rc" in
        0) return 0 ;;
        1)
          # #484: ci_pending goes through the same #473 re-run/classify gate as ci_red — a ci_pending hold whose
          # checks finish red needs the same treatment, not "not cleared" forever. ci_infra_gate sets AR_FINAL=1
          # only when it has actually classified a real (non-infra) failure, as opposed to still pending, a
          # just-issued re-run, or a read error — those stay "not cleared" (rc 1) so the hold just stays parked.
          case "$cls" in
            ci_red|ci_pending)
              AR_FINAL=""
              ci_infra_gate "$repo" "$issue" "$pr" && return 0
              [ "$AR_FINAL" = 1 ] && return 3
              return 1 ;;
            *) return 1 ;;
          esac ;;
        8) return 1 ;;
        *) AR_ERR="pr checks rc=$rc"; return 2 ;;
      esac ;;
  esac
  return 1
}

# #473 CI infrastructure re-run. Failure classes (ci-classify.sh decides from the failed-step log):
#   infrastructure: container start failure at "Initialize containers", exit 137 / OOM / Killed,
#                   ENOSPC ("No space left on device"), runner lost, and the PR-description "User-facing change" format check
#   real:           assertion errors, tsc errors, lint errors, unit-test failures, and any log it cannot read (never tolerated)
# On a ci_red or ci_pending (#484) BLOCKED with a failing PR check: EVERY failing check is classified from its log
# FIRST (#708 — classify before any re-run, so a deterministic real failure never gets blindly re-run and read as
# "pending"). Only when every failing check classifies infrastructure does it re-run the failed jobs once per PR
# head (gh run rerun --failed), recording the head in $PIPE/orch-<rk>.ci-rerun; a later tick with the same head and
# still only infrastructure-class failures returns 0 (relaunch) with AR_NOTE naming the tolerated checks, so
# agents/deployer.md may merge to STAGING only. Any real failure, pending check or read error returns 1 (stay held).
# #484/#708: on a real (non-infra) classified failure — the only "stay held" outcome that will never clear on its
# own, as opposed to still-pending checks, a just-issued re-run, or a read error — also sets AR_FINAL=1 so the
# caller (autoretry_cleared) can tell the two apart and hand the hold off to "waiting on JP" instead of parking it
# forever. A real failure is never re-run: no `gh run rerun`, no `[ci-rerun]` log line, no $PIPE/orch-<rk>.ci-rerun
# write, even on the very first tick for that head.
ci_infra_gate() {
  local repo=$1 issue=$2 pr=$3 rk stf head checks rows name link run job runs log cls ccrc tol="" exrows="" hv base exl xl xr xpath
  AR_NOTE=""; AR_FINAL=""
  rk=$(rk_of "$repo" "$issue"); stf="$PIPE/orch-$rk.ci-rerun"
  hv=$(cd "$repo" && gh pr view "$pr" --json headRefOid,baseRefName --jq '.headRefOid, .baseRefName' 2>/dev/null </dev/null) || return 1
  head=$(printf '%s\n' "$hv" | sed -n 1p); base=$(printf '%s\n' "$hv" | sed -n 2p)   # #725: base rides on the head read
  [ -n "$head" ] || return 1
  checks=$(cd "$repo" && gh pr checks "$pr" --json name,bucket,link 2>/dev/null </dev/null)
  [ -n "$checks" ] || return 1
  printf '%s' "$checks" | jq -e 'any(.[]; .bucket == "pending")' >/dev/null 2>&1 && return 1   # still running: wait
  rows=$(printf '%s' "$checks" | jq -r '.[] | select(.bucket == "fail") | [.name, (.link // "")] | @tsv' 2>/dev/null)
  [ -n "$rows" ] || return 1
  # #725: agents/deployer.md (JP 2026-09-22) keeps the sales tool's `Playwright E2E` job (job `e2e` of
  # .github/workflows/e2e-tests.yml) out of the merge gate on STAGING, so it is neither re-run nor classified here (it is
  # only dropped from the failing set; the deployer re-applies its own merge-base job-key rule before merging). Matched
  # by workflow file, not display name alone: the check must be named `Playwright E2E` and its run must be the
  # `e2e-tests.yml` file (read from the run; the job key itself is not on the checks API). Staging
  # base only: a main/release PR and jpmoya/claude-agents keep it as a gate. With nothing gating left the hold clears
  # (relaunch the deployer) instead of the silent return 1 below.
  if [ "$base" = staging ] && [ "$(repo_slug "$repo")" != "jpmoya/claude-agents" ]; then
    exl=$(printf '%s' "$checks" | jq -r '.[] | select(.bucket == "fail" and .name == "Playwright E2E") | (.link // "")' 2>/dev/null)
    while IFS= read -r xl; do
      [ -n "$xl" ] || continue
      xr=$(printf '%s' "$xl" | sed -nE 's#.*/actions/runs/([0-9]+).*#\1#p'); [ -n "$xr" ] || continue
      xpath=$(cd "$repo" && gh api "repos/$(repo_slug "$repo")/actions/runs/$xr" --jq .path 2>/dev/null </dev/null) || continue
      [ "${xpath%%@*}" = ".github/workflows/e2e-tests.yml" ] || continue
      exrows="${exrows:+$exrows
}Playwright E2E	$xl"
    done <<< "$exl"
    if [ -n "$exrows" ]; then
      rows=$(printf '%s\n' "$rows" | grep -vxFf <(printf '%s\n' "$exrows") || true)
      if [ -z "$rows" ]; then
        AR_NOTE="only the deployer-exempt Playwright E2E fails on staging (not a merge gate, JP 2026-09-22)"
        return 0
      fi
    fi
  fi
  while IFS=$'\t' read -r name link; do
    run=$(printf '%s' "$link" | sed -nE 's#.*/actions/runs/([0-9]+).*#\1#p')
    job=$(printf '%s' "$link" | sed -nE 's#.*/job/([0-9]+).*#\1#p')
    [ -n "$run" ] || return 1
    log=$(cd "$repo" && { if [ -n "$job" ]; then gh run view "$run" --job "$job" --log-failed; else gh run view "$run" --log-failed; fi; } 2>/dev/null </dev/null) || return 1
    # #484: an empty log is a read error (truncated/slow write), not a classified failure — ci-classify.sh would
    # call it "real" too, but that is not final: stay held and let a later tick read the log once it is there.
    [ -n "$(printf '%s' "$log" | tr -d '[:space:]')" ] || return 1
    cls=$(printf '%s\n' "$log" | "$HERE/ci-classify.sh" "$name"); ccrc=$?
    if [ "$ccrc" -ne 0 ]; then AR_FINAL=1; return 1; fi   # #484/#708: a real failure — final, never re-run
    tol="${tol:+$tol; }$name (${cls#infra:})"
  done <<< "$rows"
  if [ "$(cat "$stf" 2>/dev/null)" != "$head" ]; then
    runs=$(printf '%s\n' "$rows" | sed -nE 's#.*/actions/runs/([0-9]+).*#\1#p' | sort -u)
    [ -n "$runs" ] || return 1
    local jok=0
    for run in $runs; do
      # #725: an exempt job dropped above that shares this run (E2E Tests holds Vitest/Quality too) must not be
      # re-run with it: re-run the gating jobs one by one instead of `--failed`.
      if [ -n "$exrows" ] && printf '%s\n' "$exrows" | grep -q "/actions/runs/$run/"; then
        for job in $(printf '%s\n' "$rows" | grep "/actions/runs/$run/" | sed -nE 's#.*/job/([0-9]+).*#\1#p'); do
          if (cd "$repo" && gh run rerun "$run" --job "$job" >/dev/null 2>&1 </dev/null); then jok=1
          else
            # GitHub refuses a job re-run on a run already re-running: once one job of this run went through, the
            # later refusals are expected and must not skip recording the head (one re-run per head).
            slog "[ci-rerun] #$issue — rerun of run $run job $job failed"; [ "$jok" = 1 ] || return 1
          fi
        done
        continue
      fi
      (cd "$repo" && gh run rerun "$run" --failed >/dev/null 2>&1 </dev/null) \
        || { slog "[ci-rerun] #$issue — rerun of run $run failed"; return 1; }
    done
    printf '%s\n' "$head" > "$stf"
    slog "[ci-rerun] #$issue — re-ran failed jobs once on ${head:0:12} (run(s): $(echo $runs))"
    return 1
  fi
  AR_NOTE="only infrastructure-class checks fail after one re-run of ${head:0:12}: $tol"
  return 0
}

# Loop-cap resume: a loop-cap stop is held "needs a relaunch after it is resolved", and nothing re-read it (#1141 sat 161 h).
# held_by_loopcap <rk> <issue> — local state only: the hold has no alert (gate/spend holds write one) and the run's newest
# deliberate-stop validate row in runs.jsonl is a loop-cap one (same stage list as the exit handler above).
held_by_loopcap() {
  [ -s "$PIPE/orch-$1.alert" ] && return 1
  [ -f "$HOME/.claude/pipeline/runs.jsonl" ] || return 1
  [ "$(python3 - "$HOME/.claude/pipeline/runs.jsonl" "$2" <<'PY' 2>/dev/null
import json, sys
last = ""
for line in open(sys.argv[1]):
    try: r = json.loads(line)
    except ValueError: continue
    if (r.get("issue") == int(sys.argv[2]) and r.get("event") == "validate" and r.get("result") == "fail"
            and r.get("stage") in ("structural", "delegated-decision", "loop-cap", "hand-to-jp")):
        last = r.get("stage")
print(last)
PY
)" = "loop-cap" ]
}
LOOPCAP_THROTTLE_SECS=300

held_nocheckout=""; held_nocheckout_n=0; held_direct=""
for f in "$PIPE"/orch-*.held; do
  [ -e "$f" ] || break
  rk=$(basename "$f" .held); rk=${rk#orch-}; issue=${rk##*-}
  repo=$(repo_dir_current "$(cat "$PIPE/orch-$rk.repo" 2>/dev/null || echo "")")   # #792: old checkout dir names map to the renamed sibling
  [ -n "$repo" ] || continue
  [ -f "$PIPE/orch-$rk.stopped" ] || [ -f "$PIPE/orch-$rk.done" ] && continue
  # #882: a hold left from before its repo went direct-route is never reminded, resumed, relaunched or retried (no NOTE, no queue file).
  if direct_route_repo "$(repo_slug "$repo")"; then held_direct="$held_direct #$issue"; continue; fi
  jp_gate_remind "$rk" "$issue" "$repo"   # #677: one reminder per JP-gate hold
  if [ -f "$PIPE/orch-$rk.startgate" ]; then startgate_resume "$rk" "$issue" "$repo"; continue; fi   # #677: held on a start-gate
  # #796: a run whose repo path is still not a directory after #792's old-name mapping (repo_dir_current) can never resolve its repo name, so its
  # [answered] and [auto-retry] reads always failed, one logged failure per run per tick. Skip it here and say so once, summarised.
  if [ ! -d "$repo" ]; then held_nocheckout="$held_nocheckout #$issue"; held_nocheckout_n=$((held_nocheckout_n + 1)); continue; fi
  answered_relaunch "$rk" "$issue" "$repo" && continue   # #780: JP answered the question that paused it: relaunch (one per answer id)
  held_read_recent_fail "$rk" auto-retry && continue   # #796: this check's read of the run failed a moment ago: no repeat call
  n=$(tr -dc '0-9' 2>/dev/null < "$PIPE/orch-$rk.autoretry"); n=${n:-0}
  is_lc=0; held_by_loopcap "$rk" "$issue" && is_lc=1
  [ "$n" -lt "$AUTORETRY_MAX" ] || [ "$is_lc" -eq 1 ] || continue
  stamp="$PIPE/orch-$rk.autoretry-check"
  last=$(file_mtime "$stamp")
  thr=$AUTORETRY_THROTTLE_SECS; [ "$is_lc" -eq 1 ] && thr=$LOOPCAP_THROTTLE_SECS
  if [ -n "$last" ] && [ $(( $(date +%s) - last )) -lt "$thr" ]; then continue; fi
  touch "$stamp" 2>/dev/null || true   # throttle failed checks too

  # Local state first (#269): no API call for a run that is not parked on a BLOCKED
  ar_ec=""; [ -f "$PIPE/orch-$rk.exit-class" ] && ar_ec=$(tr -s ' \t' ' ' < "$PIPE/orch-$rk.exit-class" | head -1)
  [ "$ar_ec" = "rate_limited monthly_spend" ] && continue
  if [ -s "$PIPE/orch-$rk.alert" ] && ! grep -q 'BLOCKED' "$PIPE/orch-$rk.alert" 2>/dev/null; then continue; fi
  # #484: already handed off to "waiting on JP" on an earlier tick (real CI failure, never clearing) — once per
  # hold, not every tick. No new state: the hand-off is visible in the alert text itself (the generic #271
  # "waiting on JP" gate alert for an unrelated reason does not carry this phrase, so it is still retried below).
  if [ -s "$PIPE/orch-$rk.alert" ] && grep -q 'finished red (real failure)' "$PIPE/orch-$rk.alert" 2>/dev/null; then continue; fi

  info=$(issue_info_rest "$repo" "$issue") \
    || { touch "$PIPE/orch-$rk.read-fail-auto-retry" 2>/dev/null || true; slog "[auto-retry] #$issue — issue read failed: ${info:-no error text}"; autoretry_alert "$issue" "issue read"; continue; }
  [ "$(printf '%s' "$info" | jq -r '.state // empty')" = "OPEN" ] || continue
  if [ "$is_lc" -eq 1 ]; then
    # Resume only on a delegated decision ([delivery-lead] DECISION / JP CONFIRMED, legacy [project-manager] spelling) with a higher
    # issuecomment id than the baseline: the newest "loop-cap hold resumed" NOTE, else the newest loop-cap gate comment (BLOCKED / TEST DEFECT / FAIL / TESTS FAIL / IMPLEMENTED; later non-gate comments never move it).
    # Invariant (#560): ordering is by issuecomment id, never createdAt/mtime (GitHub stamps can be skewed). A refused decision is
    # followed by a new resumed NOTE with a higher id, so it cannot resume twice; the orchestrator still checks Resolves:.
    if printf '%s' "$info" | jq -e '
        def l1: (.body | select(type == "string") | split("\n")[0] | rtrimstr("\r")) // "";
        def isdec: l1 as $l | ($l == "**[delivery-lead] DECISION**" or $l == "**[delivery-lead] JP CONFIRMED**"
            or $l == "**[project-manager] DECISION**" or $l == "**[project-manager] JP CONFIRMED**");
        [.comments[] | select((.id | type) == "number")] as $cs
        | ([$cs[] | select(l1 | startswith("**[supervisor] NOTE** loop-cap hold resumed")) | .id] | max) as $rn
        | (if $rn != null then $rn
           else ([$cs[] | select((l1 | test("^\\*\\*\\[[^]]+\\] (BLOCKED|TEST DEFECT|FAIL|TESTS FAIL|IMPLEMENTED)")) and (isdec | not)) | .id] | max) // 0 end) as $base
        | [$cs[] | select(isdec and .id > $base)] | length > 0' >/dev/null 2>&1; then
      if ! (cd "$repo" && gh issue comment "$issue" --body "**[supervisor] NOTE** loop-cap hold resumed: a delegated decision was posted after the stop" >/dev/null 2>&1 </dev/null); then
        slog "[loopcap-resume] #$issue — NOTE post failed, staying held"
        continue
      fi
      rm -f "$PIPE/orch-$rk.held" "$PIPE/orch-$rk.alert"
      python3 - "$issue" "$repo" "$QUEUE/orch-$rk.json" "$(date -u +%FT%TZ)" "$PIPE/orch-$rk.extra" <<'PY' 2>/dev/null
import json, sys
issue, repo, out, ts, ex = sys.argv[1:6]
try: extra = open(ex).read()
except Exception: extra = ''
json.dump({'issue': issue, 'repo': repo, 'extra': extra, 'reason': 'queued', 'queued_at': ts, 'not_before': 0}, open(out, 'w'))
PY
      slog "[loopcap-resume] #$issue — decision posted after the loop-cap stop, relaunching"
      report_status_async "auto-retry"
    fi
    continue
  fi
  [ "$n" -lt "$AUTORETRY_MAX" ] || continue
  cls=$(blocked_class_of "$info")
  case "|$(autoretry_classes)|" in *"|$cls|"*) ;; *) continue ;; esac

  AR_NOTE=""
  autoretry_cleared "$repo" "$issue" "$cls" "$info"; rc=$?
  if [ "$rc" -eq 2 ]; then
    slog "[auto-retry] #$issue — $cls check failed: $AR_ERR"
    autoretry_alert "$issue" "$AR_ERR"
    continue
  fi
  if [ "$rc" -eq 3 ]; then
    # #484: ci_infra_gate classified a real (non-infra) failure — this hold will never clear on its own. Hand it
    # off to the existing #271 "waiting on JP" alert (same text/Slack-notify shape), once per hold: the "finished
    # red (real failure)" phrase it carries is what the early check above recognizes on later ticks, so this
    # branch does not re-fire every tick. Counter untouched (it is not a clear-and-relaunch).
    blk_marker=$(blocked_marker_of "$info"); [ -n "$blk_marker" ] || blk_marker="Blocked on: $cls"
    slog "[auto-retry] #$issue — $cls finished red (real failure), waiting on JP"
    printf '%s Pipeline #%s waiting on JP — %s — finished red (real failure); relaunch (or re-add %s) after acting\n' "$(date -u +%FT%TZ)" "$issue" "$blk_marker" "$LABEL_GO" > "$PIPE/orch-$rk.alert"
    report_status_async "held"
    gate_reason=$(printf '%s' "$blk_marker" | sed 's/\*\*\[[^]]*\]\*\* *//; s/^ *//; s/ *$//'); [ -n "$gate_reason" ] || gate_reason="$blk_marker"
    notify_engineering "$issue" ":hand:" "Waiting on you — $gate_reason (finished red, real failure)" "$(cd "$repo" && gh api repos/{owner}/{repo} --jq .full_name 2>/dev/null || echo "unknown")"
    continue
  fi
  [ "$rc" -eq 0 ] || continue

  n=$((n + 1))
  # NOTE first: the relaunched orchestrator resumes on it. If it cannot be posted, stay held for the next tick.
  if ! (cd "$repo" && gh issue comment "$issue" --body "**[supervisor] NOTE** auto-retry $n/$AUTORETRY_MAX: $cls cleared${AR_NOTE:+ — $AR_NOTE}" >/dev/null 2>&1 </dev/null); then
    slog "[auto-retry] #$issue — NOTE post failed, staying held"
    autoretry_alert "$issue" "issue comment"
    continue
  fi
  echo "$n" > "$PIPE/orch-$rk.autoretry"
  rm -f "$PIPE/orch-$rk.held" "$PIPE/orch-$rk.alert"
  python3 - "$issue" "$repo" "$QUEUE/orch-$rk.json" "$(date -u +%FT%TZ)" "$PIPE/orch-$rk.extra" <<'PY' 2>/dev/null
import json, sys
issue, repo, out, ts, ex = sys.argv[1:6]
try: extra = open(ex).read()
except Exception: extra = ''
json.dump({'issue': issue, 'repo': repo, 'extra': extra, 'reason': 'queued', 'queued_at': ts, 'not_before': 0}, open(out, 'w'))
PY
  slog "[auto-retry] #$issue — $cls cleared, relaunching ($n/$AUTORETRY_MAX)"
  report_status_async "auto-retry"
done
# #796: one summary for the held runs skipped above (at most every HELD_SKIP_LOG_SECS, so a standing condition is not a line per tick)
if [ "$held_nocheckout_n" -gt 0 ]; then
  _hs_last=$(file_mtime "$PIPE/held-nocheckout.logged")
  if [ -z "$_hs_last" ] || [ $(( $(date +%s) - _hs_last )) -ge "${HELD_SKIP_LOG_SECS:-600}" ]; then
    slog "[held-skip] $held_nocheckout_n held run(s) skipped: their recorded repo directory no longer exists, so the answered and auto-retry reads cannot resolve a repo name:$held_nocheckout"
    touch "$PIPE/held-nocheckout.logged" 2>/dev/null || true
  fi
  unset _hs_last
fi
# #882: one line per tick for the direct-route holds skipped above (no throttle state); `launcher.sh stop <N>` clears one.
[ -z "$held_direct" ] || slog "[held-skip] held run(s) of direct-route repos skipped, never resumed by the supervisor:$held_direct"

tick_mark step1b-autoretry
# 2. Drain queue (up to DRAIN_MAX_PER_TICK items per tick, oldest queued_at first)
# Capacity is decided once per tick; the drain and the dispatch step (5) share the result. A slot freed mid-tick is
# never launched into by step 5 on this decision; when the drain took the slot or none is free, step 5 still claims its
# top candidate and launcher.sh queues it (#714), so new agent-go tickets get a place in the oldest-first line even
# while relaunches keep the queue busy.
# Audit 2026-11-18: up to DRAIN_MAX_PER_TICK entries per tick (15 queued Mac tickets drained one per 6-16 min tick while 1-4 of
# 7 slots were busy). The first launch uses the tick's single capacity decision above; each further one re-checks has_capacity
# and also needs MEM_FLOOR_MB + DRAIN_MEM_PER_LAUNCH_MB x launches-already-made free, because free memory lags a run that just started.
HAS_CAP=0; drain_launched=0; dispatch_hold=0; drain_n=0; drain_stop=""
has_capacity && HAS_CAP=1
DRAIN_MAX=${DRAIN_MAX_PER_TICK:-3}; case "$DRAIN_MAX" in ''|*[!0-9]*|0) DRAIN_MAX=1 ;; esac   # garbage or 0 -> the old one per tick
DRAIN_MEM=${DRAIN_MEM_PER_LAUNCH_MB:-1200}; case "$DRAIN_MEM" in ''|*[!0-9]*) DRAIN_MEM=1200 ;; esac
while [ "$launched" -eq 0 ] && [ "$HAS_CAP" -eq 1 ] || [ "$drain_n" -gt 0 ]; do
  if [ "$drain_n" -gt 0 ]; then   # an extra launch this tick: slots and memory must still allow it
    if [ "$drain_n" -ge "$DRAIN_MAX" ]; then drain_stop="cap $DRAIN_MAX per tick"
    elif ! has_capacity; then drain_stop="no free slot or memory below the floor"
    elif [ "$(mem_available_mb)" -lt $(( MEM_FLOOR_MB + drain_n * DRAIN_MEM )) ]; then drain_stop="memory $(mem_available_mb)MB < floor ${MEM_FLOOR_MB}MB + ${drain_n}x${DRAIN_MEM}MB reserved for this tick's launches"; fi
    if [ -n "$drain_stop" ]; then
      ls "$QUEUE"/orch-*.json >/dev/null 2>&1 && slog "[drain] stopping after $drain_n launch(es): $drain_stop; the rest wait for the next tick"
      break
    fi
  fi
  now_epoch=$(date +%s)
  best_qf=""
  best_issue=""
  best_rk=""
  best_key=""

  for qf in "$QUEUE"/orch-*.json; do
    [ -e "$qf" ] || break
    not_before=$(python3 -c "import json; print(json.load(open('$qf')).get('not_before',0))" 2>/dev/null || echo 0)
    [ "$now_epoch" -lt "$not_before" ] && continue

    q_issue=$(python3 -c "import json; print(json.load(open('$qf'))['issue'])" 2>/dev/null)
    q_repo_chk=$(python3 -c "import json; print(json.load(open('$qf'))['repo'])" 2>/dev/null)
    if [ -z "$q_issue" ] || [ -z "$q_repo_chk" ]; then   # #539: 0-byte/unparseable entry — purge, never launch a blank ticket
      rm -f "$qf"
      slog "[drain-skip] ${qf##*/} — blank issue/repo (unparseable queue entry), purging"
      notify_engineering "${qf##*/}" ":warning:" "purged blank queue entry ${qf##*/} (unparseable)" "${q_repo_chk:-unknown/unknown}"
      continue
    fi
    q_rk=${qf##*/orch-}; q_rk=${q_rk%.json}
    case "$q_rk" in *[!0-9]*) ;; *) q_rk=$(rk_of "$(python3 -c "import json; print(json.load(open('$qf'))['repo'])" 2>/dev/null)" "$q_issue") ;; esac   # legacy queue name: never write legacy names
    # Skip if tombstoned (stopped, held, or done)
    if [ -f "$PIPE/orch-$q_rk.stopped" ] || [ -f "$PIPE/orch-$q_rk.held" ] || [ -f "$PIPE/orch-$q_rk.done" ]; then
      sentry_slot_release "$qf"   # #182: a launch counted at queue time that never started gives its place back
      rm -f "$qf"
      slog "[drain-skip] #$q_issue — tombstoned, purging queue entry"
      continue
    fi
    # Skip if already running
    if [ -f "$PIPE/orch-$q_rk.pid" ] && kill -0 "$(cat "$PIPE/orch-$q_rk.pid")" 2>/dev/null; then
      sentry_slot_release "$qf"   # #182
      rm -f "$qf"
      slog "[drain-skip] #$q_issue — already running, purging queue entry"  # #551
      continue
    fi

    # Order key: queued_at epoch (fallback: file mtime when missing/unparseable), then issue number
    q_key=$(python3 -c "
import json, os, datetime
f='$qf'
try:
    t=datetime.datetime.strptime(json.load(open(f))['queued_at'], '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=datetime.timezone.utc).timestamp()
except Exception:
    t=os.path.getmtime(f)
print('%d %d' % (int(t), int('$q_issue')))
" 2>/dev/null)
    [ -z "$q_key" ] && q_key="$(stat -c %Y "$qf" 2>/dev/null || stat -f %m "$qf") ${q_issue//[!0-9]/}"
    if [ -z "$best_qf" ] || python3 -c "import sys; a=tuple(map(int,'$q_key'.split())); b=tuple(map(int,'$best_key'.split())); sys.exit(0 if a<b else 1)"; then
      best_qf="$qf"
      best_issue="$q_issue"
      best_rk="$q_rk"
      best_key="$q_key"
    fi
  done

  if [ -n "$best_qf" ]; then
    q_repo=$(python3 -c "import json; print(json.load(open('$best_qf'))['repo'])" 2>/dev/null)
    q_repo=$(repo_dir_current "$q_repo")   # #792: a queue entry written before the rename names the old checkout directory
    q_extra=$(python3 -c "import json; print(json.load(open('$best_qf')).get('extra',''))" 2>/dev/null)
    q_reason=$(python3 -c "import json; print(json.load(open('$best_qf')).get('reason','queued'))" 2>/dev/null)
    restart_n=0
    if [ "$q_reason" = "auto-restart" ] && [ -f "$PIPE/orch-$best_rk.restarts" ]; then
      restart_n=$(python3 -c "import json; print(json.load(open('$PIPE/orch-$best_rk.restarts')).get('count',0))" 2>/dev/null || echo 0)
    fi

    q_wait=$(python3 -c "
import json, datetime, time
try:
    t = datetime.datetime.strptime(json.load(open('$best_qf'))['queued_at'], '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=datetime.timezone.utc).timestamp()
    print(max(0, int(time.time() - t)))
except Exception:
    pass
" 2>/dev/null)
    # #178: a cap exit is not counted, so count may be 0; the relaunch still needs its (cap) preamble
    [ "$q_reason" = "auto-restart" ] && [ "$restart_n" -eq 0 ] && [ -f "$PIPE/orch-$best_rk.cap-exit" ] && restart_n=1
    do_launch "$q_repo" "$best_issue" "$q_extra" "$restart_n" "$q_reason" "$q_wait" "$best_rk"; dl_rc=$?
    case $dl_rc in
      0) rm -f "$best_qf"; launched=1; drain_launched=1; drain_n=$((drain_n + 1)) ;;
      1) sentry_slot_release "$best_qf"; rm -f "$best_qf"; [ "$drain_n" -gt 0 ] || break ;;   # #438: the other host holds the claim; drop our queue entry (#182: and its counted place)
      *) break ;;              # #438: claim unreadable; keep the entry for the next tick
    esac
  else
    break
  fi
done

tick_mark step2-drain
gh_class normal   # steps 3-5 and the goal step: not run below GH_QUOTA_ESSENTIAL_BELOW
if [ "$T_NORMAL" = 1 ]; then
# 3. Label lifecycle — agent-in-progress means "an orchestrator owns this somewhere"; drop it once this machine
#    finished (done), parked (held: gate or escalation), stopped, or dead with no pending relaunch.
for f in "$PIPE"/orch-*.pid; do
  [ -e "$f" ] || break
  rk=$(basename "$f" .pid); rk=${rk#orch-}; issue=${rk##*-}   # <owner>_<repo>-<N>; an unmigrated legacy bare <N> reads as is
  repo=$(repo_dir_current "$(cat "$PIPE/orch-$rk.repo" 2>/dev/null || echo "")")   # #792: old checkout dir names map to the renamed sibling
  [ -z "$repo" ] && continue
  kill -0 "$(cat "$f")" 2>/dev/null && continue
  if   [ -f "$PIPE/orch-$rk.done" ];    then clear_in_progress "$repo" "$issue" done "$rk"
  elif [ -f "$PIPE/orch-$rk.held" ];    then clear_in_progress "$repo" "$issue" held "$rk"
  elif [ -f "$PIPE/orch-$rk.stopped" ]; then clear_in_progress "$repo" "$issue" stopped "$rk"
  elif [ ! -f "$QUEUE/orch-$rk.json" ]; then
    # #208: step 1 owns a fresh death (it queues the restart); act only once it has logged the exit, or for
    # pre-#138 runs that never get a run-id.
    if [ -f "$PIPE/orch-$rk.exit-logged" ] || [ ! -f "$PIPE/orch-$rk.run-id" ]; then
      clear_in_progress "$repo" "$issue" "dead-no-queue" "$rk"
      slog "[label] #$issue — process dead, no queue entry, cleared orphaned label"
    else
      slog "[label] #$issue — process dead, exit not yet handled by step 1; label kept"
      pipeline_event label_clear_deferred --arg level warn --arg route supervisor/step3 --argjson issue "$issue" \
        --arg release "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse HEAD 2>/dev/null || echo unknown)"
    fi
  fi
done

# #676 — shared by 3b (intake-* state) and 3c (spec-* state): a run that exited with no handoff marker is classified, and a
# give-up is no longer permanent. <k> is the run's state stem (intake_key / spec_key); <kind> is the word `intake` or `spec`.
#   limit      the run's log says "hit your … limit" (limit_kind_of): never counted, never gives up. The issue is released and
#              nothing is launched by 3b/3c on this host until $PIPE/intake-limit-until (an epoch) has passed.
#   transient  not a limit, and the exit code is non-zero or was never written: released without counting, claimable again
#              after $PIPE/<k>.retry-after; at most INTAKE_MAX_TRANSIENT per give-up cycle ($PIPE/<k>.transients).
#   failed     exit 0 and no marker (or the transient allowance is spent): the existing flow, one more run then give up.
# MIN_RUN_SECS is deliberately not used: a healthy intake run takes about 40 s, so it would class every failure as transient.
# .attempts is incremented at launch, so a released run's increment is taken back: a limit or transient exit never counts.
# .launched-at (launch epoch) outlives a released run and is cleared at done / give-up, so its presence at claim time means
# "same cycle": the claim then keeps .attempts and the launch-time .sentry record instead of starting from zero.
fb_exit_class() {  # <k> → "limit:<monthly_spend|weekly|other>" | "transient" | "failed"
  local k=$1 lk code n
  lk=$(limit_kind_of "$PIPE/$k.log")
  if [ -n "$lk" ]; then echo "limit:$lk"; return 0; fi
  code=$(cat "$PIPE/$k.exit" 2>/dev/null) || code=""
  if [ "$code" = 0 ]; then echo failed; return 0; fi
  n=$(cat "$PIPE/$k.transients" 2>/dev/null) || n=0; case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if [ "$n" -ge "${INTAKE_MAX_TRANSIENT:-3}" ]; then echo failed; else echo transient; fi
}
fb_iso() {  # <epoch> → UTC, to the minute (the give-up NOTE and the log)
  python3 -c "import sys,datetime; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime('%Y-%m-%dT%H:%MZ'))" "$1" 2>/dev/null || echo "?"
}
fb_limit_active() {  # 0 while the host-wide limit stamp is in the future: 3b and 3c launch nothing, post no claim
  local u; u=$(cat "$PIPE/intake-limit-until" 2>/dev/null) || return 1
  case "$u" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(date +%s)" -lt "$u" ]
}
# fb_release <kind> <k> <owner/repo> <issue> <class> — a limit or transient exit: put the issue back in its queue (3b re-adds
# user-feedback-intake; 3c never re-adds a label it did not remove), take the run's attempt back, set the wait, clear the run's
# state (.sentry, .transients and .launched-at are kept). Returns 1, with nothing changed, when the label write failed (the next
# tick classifies the same exit again). One log line, no issue comment.
fb_release() {
  local kind=$1 k=$2 repo=$3 num=$4 cls=$5 now a n back till cur
  if [ "$kind" = intake ]; then
    gh issue edit "$num" --repo "$repo" --remove-label "$LABEL_IN_PROGRESS" --add-label user-feedback-intake >/dev/null 2>&1
  else
    gh issue edit "$num" --repo "$repo" --remove-label "$LABEL_IN_PROGRESS" >/dev/null 2>&1
  fi || { slog "[$kind] $repo#$num exit class=${cls%%:*} — label write failed, release retried next tick"; return 1; }
  now=$(date +%s)
  a=$(cat "$PIPE/$k.attempts" 2>/dev/null) || a=0; case "$a" in ''|*[!0-9]*) a=0 ;; esac
  [ "$a" -gt 0 ] && echo $((a - 1)) > "$PIPE/$k.attempts"
  case "$cls" in
    limit:*)
      if [ "${cls#limit:}" = monthly_spend ]; then back=${INTAKE_LIMIT_BACKOFF_SPEND_SECS:-21600}; else back=${RATE_LIMIT_BACKOFF_SECS:-3600}; fi
      till=$((now + back))
      cur=$(cat "$PIPE/intake-limit-until" 2>/dev/null) || cur=0; case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
      [ "$cur" -gt "$till" ] && till=$cur   # a longer wait already set by another run stands
      echo "$till" > "$PIPE/intake-limit-until"
      mv -f "$PIPE/$k.log" "$PIPE/$k.log.prev" 2>/dev/null   # the next run's exit must not be classified on this run's limit line
      slog "[$kind] $repo#$num exit class=limit kind=${cls#limit:} — released, not counted; no intake/spec launch on this host until $(fb_iso "$till")" ;;
    *)
      n=$(cat "$PIPE/$k.transients" 2>/dev/null) || n=0; case "$n" in ''|*[!0-9]*) n=0 ;; esac
      n=$((n + 1)); echo "$n" > "$PIPE/$k.transients"
      back=${TRANSIENT_BACKOFF[$((n - 1))]:-${TRANSIENT_BACKOFF[$(( ${#TRANSIENT_BACKOFF[@]} - 1 ))]}}
      echo $((now + back)) > "$PIPE/$k.retry-after"
      slog "[$kind] $repo#$num exit class=transient ($n/${INTAKE_MAX_TRANSIENT:-3} this cycle, exit $(cat "$PIPE/$k.exit" 2>/dev/null || echo none)) — released, not counted; retry after ${back}s" ;;
  esac
  rm -f "$PIPE/$k".{id,pid,path,exit,exit-seen}
}
# fb_giveup <kind> <k> <owner/repo> <issue> — the cycle is over: count it in .giveups and park the issue (.gaveup). Not final
# (fewer than INTAKE_MAX_GIVEUPS cycles): a NOTE with the retry time; fb_claimable lets it through again once .gaveup is
# INTAKE_GAVEUP_RETRY_SECS old. Final: a NOTE, one #engineering message and a tagged failure line; .gaveup stays for good.
fb_giveup() {
  local kind=$1 k=$2 repo=$3 num=$4 n max=${INTAKE_MAX_GIVEUPS:-4} when
  n=$(cat "$PIPE/$k.giveups" 2>/dev/null) || n=0; case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  if [ "$n" -lt "$max" ]; then
    when=$(fb_iso $(( $(date +%s) + ${INTAKE_GAVEUP_RETRY_SECS:-21600} )))
    gh issue comment "$num" --repo "$repo" --body "**[supervisor] NOTE** $kind failed (cycle $n/$max); automatic retry after $when." >/dev/null 2>&1
    slog "[$kind] $repo#$num gave up (cycle $n/$max): no handoff marker; automatic retry after $when"
  else
    gh issue comment "$num" --repo "$repo" --body "**[supervisor] NOTE** $kind failed $max cycles; needs manual triage." >/dev/null 2>&1
    notify_engineering "$num" ":warning:" "$kind gave up after $max cycles — needs manual triage" "$repo"
    slog "[$kind] $repo#$num gave up for good after $max cycles: needs manual triage; release=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown) environment=$(hostname -s 2>/dev/null || echo unknown) route=intake-giveup"
  fi
  echo "$n" > "$PIPE/$k.giveups"; touch "$PIPE/$k.gaveup"
  rm -f "$PIPE/$k".{id,pid,path,exit,exit-seen,sentry,launched-at,retry-after}
}
# fb_claimable <k> — may the claim loop take this issue now? No while a give-up is younger than INTAKE_GAVEUP_RETRY_SECS, after
# the final one (.giveups >= INTAKE_MAX_GIVEUPS; an unreadable count reads as final), or before .retry-after. An expired give-up
# is cleared here (.gaveup, .attempts, .transients): the next cycle starts from zero, .giveups keeps the count.
fb_claimable() {
  local k=$1 g at ra now; now=$(date +%s)
  if [ -e "$PIPE/$k.gaveup" ]; then
    g=0; if [ -e "$PIPE/$k.giveups" ]; then g=$(cat "$PIPE/$k.giveups" 2>/dev/null) || g=""; fi
    case "$g" in ''|*[!0-9]*) return 1 ;; esac
    [ "$g" -lt "${INTAKE_MAX_GIVEUPS:-4}" ] || return 1
    at=$(_rs_mtime "$PIPE/$k.gaveup"); case "$at" in ''|*[!0-9]*) return 1 ;; esac
    [ $(( now - at )) -ge "${INTAKE_GAVEUP_RETRY_SECS:-21600}" ] || return 1
    rm -f "$PIPE/$k".{gaveup,attempts,transients}
    slog "[${k%%-*}] ${k#*-} — give-up expired after cycle $g, claimable again"
  fi
  ra=$(cat "$PIPE/$k.retry-after" 2>/dev/null) || ra=0; case "$ra" in ''|*[!0-9]*) ra=0 ;; esac
  [ "$now" -ge "$ra" ]
}

tick_mark step3-label-lifecycle
# 3b. Intake — triage raw staff feedback (#114): one `user-feedback-intake` issue per tick from DISPATCH_REPOS, claimed like
#     step 5, label swapped to agent-in-progress, `claude --agent intake -p` launched detached. State is separate from the
#     orchestrator's (PIPE/intake-<owner_repo>-<n>.*) but counts against MAX_CONCURRENT. A run that exits with no [intake]
#     marker is classified (#676, fb_* above): a limit or transient exit is released without counting; a failed one gets one
#     recovery launch, then a NOTE, the label back and a give-up (.gaveup) that expires after 6h, 4 cycles at most.
intake_key() { printf 'intake-%s-%s' "${1//\//_}" "$2"; }
# #186: intake reads attacker-influenced text (staff feedback, Sentry events), so the CLI, not the prompt, bounds a run: no
#   --dangerously-skip-permissions. In `-p` mode nobody answers a permission prompt, so whatever the allow-list does not cover is
#   denied, compound and substituted commands included (each sub-command must match a rule).
#   --setting-sources ""   no user/project/local settings: ~/.claude/settings.json allows bare Bash/Write/Edit and would widen the list.
#                          It also stops ~/.claude/agents and the settings hooks loading, hence --agents and --settings below.
#   --strict-mcp-config    no MCP servers (--tools only limits built-in tools).
#   Edit(//<dir>/**)       the Write tool is checked against Edit rules (a Write(path) rule matches nothing); `//` = absolute path.
# No bare Read in either lane: the run's working directory is its INTAKE_TMP and Read/Edit are allowed only there, so the Read tool
#   and the CLI's built-in read-only Bash commands (cat, head, ls, grep ...) cannot reach config, keys or .env files; deny rules
#   name those places as well, and deny `gh ... --body-file <path>` (gh reads that file itself, outside any Read rule).
# Staff feedback (INTAKE_WRITES=gh): gh issue view|list|edit|comment|close and the two helpers.
# source:sentry (INTAKE_WRITES=decision-file): no Bash tool at all, only Read and Write inside INTAKE_TMP. The supervisor puts
#   issue.json and candidates.json there before the launch; the run leaves decision.json and intake_apply_decision applies it.
#   A prefix pin on `gh issue edit <N> --repo <o/r>` cannot hold: gh takes several issue numbers and the last of two --repo wins.
INTAKE_TMP_ROOT="${INTAKE_TMP_ROOT:-$LOGDIR/intake-tmp}"   # not under $PIPE: the CLI refuses writes below any `.claude` dir whatever the allow rule
intake_launch() {  # <owner/repo> <local path> <issue> <prompt>
  local k lbls nowrite=0 tmp helpers agent_md agents allow tools mode hm args; k=$(intake_key "$1" "$3")
  echo 0 > "$PIPE/$(run_key "$1" "$3")-intake-before.txt"; rm -f "$PIPE/$k.exit" "$PIPE/$k.exit-seen"
  # #176: remember a source:sentry issue at launch, so the agent removing the label cannot turn the label gate into a no-op
  lbls=$(gh issue view "$3" --repo "$1" --json labels --jq '[.labels[].name] | join(" ")' 2>/dev/null) || nowrite=1   # unreadable: never the wider list
  case " $lbls " in *" source:sentry "*) touch "$PIPE/$k.sentry" ;; esac
  # #186: a Sentry run gets no command that writes to GitHub (injected text must not reach any issue's labels, this one included);
  # staff-feedback runs keep the gh issue write commands, duplicate handling edits the canonical issue
  [ -e "$PIPE/$k.sentry" ] && nowrite=1
  tmp="$INTAKE_TMP_ROOT/${1//\//_}-$3"; rm -rf "${tmp:?}"   # per issue: <owner_repo>-<n>, fresh for every launch
  mkdir -p "$tmp" && tmp=$(cd "$tmp" && pwd -P) || slog "[intake] $1#$3 could not create $tmp — the run cannot write its body file"
  helpers=".claude/skills/orchestrate"   # the helpers by the path intake.md names (~/) and by the same path expanded
  agent_md="$HOME/.claude/agents/intake.md"; [ -f "$agent_md" ] || agent_md="$HERE/../../agents/intake.md"
  # the --agents value {"intake":{description,prompt,tools,model,effort}}: front matter + body of agents/intake.md
  agents=$(awk 'NR==1&&/^---$/{fm=1;next} fm==1&&/^---$/{fm=2;next} fm==2{print}' "$agent_md" 2>/dev/null \
    | jq -Rsc --arg fm "$(awk 'NR==1&&/^---$/{on=1;next} on&&/^---$/{exit} on{print}' "$agent_md" 2>/dev/null)" '
    def fmv($k): [$fm | split("\n")[] | select(startswith($k + ":")) | .[($k | length) + 1:] | gsub("^\\s+|\\s+$"; "") | gsub("^\"|\"$"; "")] | first // "";
    select(length > 0) | {intake: ({description: fmv("description"), prompt: ., tools: (fmv("tools") | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(. != "")))}
      + (fmv("model") | if . != "" then {model: .} else {} end) + (fmv("effort") | if . != "" then {effort: .} else {} end))}')
  [ -n "$agents" ] || slog "[intake] $1#$3 agent definition unreadable ($agent_md) — the run will fail"
  if [ "$nowrite" = 1 ]; then   # no Bash, and no handoff Stop hook either: the run cannot post a marker, the supervisor does
    mode=decision-file; hm=""; tools="Read,Write"; allow=("Read(/$tmp/**)" "Edit(/$tmp/**)")
    # everything the run may know about GitHub, fetched for it: the issue, and the other source:sentry issues to match duplicates on
    gh issue view "$3" --repo "$1" --json number,title,body,labels,state,comments > "$tmp/issue.json" 2>/dev/null || rm -f "$tmp/issue.json"
    gh issue list --repo "$1" --state all --label source:sentry --limit 100 --json number,title,state,body \
      --jq "[.[] | select(.number != $3) | {number, title, state, sentry_issue: [(.body // \"\") | split(\"\\n\")[] | select(startswith(\"Sentry-Issue:\"))], body_head: ((.body // \"\")[0:600])}]" \
      > "$tmp/candidates.json" 2>/dev/null || rm -f "$tmp/candidates.json"
  else
    mode=gh; hm='{"type":"command","command":"~/.claude/hooks/require-handoff-marker.sh"},'; tools="Bash,Read,Write"
    allow=("Bash(gh issue view:*)" "Bash(gh issue list:*)" "Bash(gh issue edit:*)" "Bash(gh issue comment:*)" "Bash(gh issue close:*)"
      "Bash(~/$helpers/intake-labels.sh:*)" "Bash(~/$helpers/find-duplicates.sh:*)"
      "Bash($HOME/$helpers/intake-labels.sh:*)" "Bash($HOME/$helpers/find-duplicates.sh:*)"
      "Read(/$tmp/**)" "Edit(/$tmp/**)")
  fi
  args=(--permission-mode default --tools "$tools" --allowedTools "${allow[@]}"
    --disallowedTools "Read(~/.claude/**)" "Read(~/.config/**)" "Read(~/.ssh/**)" "Read(//**/.env*)" "Read(//**/config.local.sh)"
    'Bash(gh * --body-file */*)' 'Bash(gh * --body-file *..*)' 'Bash(gh * --body-file *~*)' 'Bash(gh * --body-file *$*)'
    'Bash(gh *--body-file=*)' 'Bash(gh * -F*)' 'Bash(*find-duplicates.sh*--body-file*)' 'Bash(security:*)'
    --setting-sources "" --strict-mcp-config
    --settings '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/report-status-hook.sh"}]}],"Stop":[{"matcher":"","hooks":['"$hm"'{"type":"command","command":"~/.claude/hooks/report-status-hook.sh"}]}]}}'
    --agents "$agents" --agent intake)
  printf '\n===== [%s] LAUNCH intake=%s#%s =====\n' "$(date -u +%FT%TZ)" "$1" "$3" >> "$PIPE/$k.log"
  ( cd "$tmp" && PIPELINE_ISSUE="$3" PIPELINE_AGENT=intake PIPELINE_REPO="$1" PIPE="$PIPE" INTAKE_TMP="$tmp" CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 \
    nohup $SETSID bash -c 'p=$1; x=$2; shift 2; claude "$@" -p "$p"; echo $? > "$x"' _ "$4 INTAKE_TMP=$tmp INTAKE_WRITES=$mode" "$PIPE/$k.exit" "${args[@]}" \
    >> "$PIPE/$k.log" 2>&1 9>&- & echo $! > "$PIPE/$k.pid" ) 9>&-
  # ^ the outer 9>&- matters: `cd … && nohup … &` backgrounds an AND-list, so bash keeps a forked copy of this shell waiting on
  # the run, and that copy (not the nohup child, whose own 9>&- is on its line) inherited the tick's lock fd. Where the lock is
  # the fd (Linux, or a Mac with the file-lock binary) every tick then exited at the lock for as long as the run lived (#603 class).
  echo "$2" > "$PIPE/$k.path"; echo "$1 $3" > "$PIPE/$k.id"
  echo $(( $(cat "$PIPE/$k.attempts" 2>/dev/null || echo 0) + 1 )) > "$PIPE/$k.attempts"
  date +%s > "$PIPE/$k.launched-at"   # #676: launch epoch; kept across a released (limit/transient) run, cleared at done / give-up
  slog "[intake] $1#$3 launched (attempt $(cat "$PIPE/$k.attempts"))"
}
# #186: a source:sentry run cannot write to GitHub. It leaves $INTAKE_TMP/decision.json and the supervisor applies it here, to this
# issue only (repo and number come from the run's .id file, never from the decision):
#   {"verdict": "bug|noise|duplicate|blocked", "title": "...", "body_file": "body.md", "comment_file": "comment.md", "duplicate_of": N}
# Refused as a whole, each with its own logged reason: a decision.json that is a symlink, over 8192 bytes or not one JSON object,
# any other key, an unknown verdict, a title over one line / 200 chars, a file name that is not a plain file in the run's
# directory, a duplicate_of that is not a whole number or does not go with the duplicate verdict, a body that drops a
# Sentry-Issue: line, a duplicate target that is not another issue of this repo (a PR is not), and a
# title, body or comment that carries something shaped like a credential or the value of a secret this shell holds (TOKEN /
# SECRET / KEY / PASSWORD ... variables from the environment and config, and gh's own token). Values are compared in the shell
# and never printed: the log line names the variable, not its value.
# Labels come from intake-labels.sh for the verdict, kept only when on the fixed list below: the decision cannot name a label,
# and agent-go appears only when SENTRY_AUTO_GO=1 makes the helper print it, in the same write as sentry-auto-go (#182: the
# label the daily launch cap counts; its only writers are this function and sentry_label_gate (#678), each always together
# with agent-go). Title and body are applied for `bug` only.
# The marker comment goes last and is the commit point: every earlier write is idempotent and is repeated on a retry.
# Returns 0 applied; 1 nothing valid to apply (no marker follows, so the run is a failed attempt: the #676 path);
# 2 a GitHub read or write failed (state kept, retried next tick).
intake_apply_decision() {  # <owner/repo> <issue>
  local repo=$1 n=$2 d f norm v="" title="" dup=0 bf="" cf="" why="" l cur line marker adds="" ea sec val
  d=$(cd "$INTAKE_TMP_ROOT/${repo//\//_}-$n" 2>/dev/null && pwd -P) || return 1
  f="$d/decision.json"
  if [ -L "$f" ]; then why="decision.json is a symbolic link"
  elif [ ! -f "$f" ]; then return 1
  elif [ "$(wc -c < "$f")" -gt 8192 ]; then why="decision.json is over 8192 bytes"
  else
    norm=$(jq -cs '
      ["verdict","title","body_file","comment_file","duplicate_of"] as $known
      | if length != 1 or (.[0] | type) != "object" then {error: "not one JSON object"} else .[0]
      | if (keys - $known) != [] then {error: ("unknown key " + ([(keys - $known)[] | gsub("[^A-Za-z0-9_-]"; "?")] | join(", ") | .[0:60]))}
        elif (.verdict as $v | ["bug","noise","duplicate","blocked"] | index($v)) == null then {error: "unknown verdict"}
        elif ((.title // "") | (type == "string" and length <= 200 and (test("[\\n\\r]") | not))) | not then {error: "title is not one line of at most 200 characters"}
        elif ([.body_file // "", .comment_file // ""] | all(type == "string" and test("^([A-Za-z0-9][A-Za-z0-9._-]{0,80})?$"))) | not then {error: "body_file / comment_file is not a plain file name"}
        elif ((.duplicate_of // 0) | (type == "number" and . == floor and . >= 0)) | not then {error: "duplicate_of is not a positive whole number"}
        elif (.verdict == "duplicate") != ((.duplicate_of // 0) > 0) then {error: "duplicate_of goes with the duplicate verdict, and only with it"}
        else {verdict, title: (.title // ""), body_file: (.body_file // ""), comment_file: (.comment_file // ""), duplicate_of: (.duplicate_of // 0)} end
        end' "$f" 2>/dev/null)
    if [ -z "$norm" ]; then why="not valid JSON"; else why=$(printf '%s' "$norm" | jq -r '.error // ""' 2>/dev/null); fi
  fi
  if [ -z "$why" ]; then
    v=$(printf '%s' "$norm" | jq -r .verdict); title=$(printf '%s' "$norm" | jq -r .title); dup=$(printf '%s' "$norm" | jq -r .duplicate_of)
    bf=$(printf '%s' "$norm" | jq -r .body_file); cf=$(printf '%s' "$norm" | jq -r .comment_file)
    for l in "$bf" "$cf"; do
      [ -z "$l" ] && continue
      [ -f "$d/$l" ] && [ ! -L "$d/$l" ] && [ "$(wc -c < "$d/$l")" -le 60000 ] || why="$l is not a plain file in the run directory (or is too large)"
    done
  fi
  if [ -z "$why" ]; then   # nothing that looks like, or is, a credential is ever published (title, body, comment)
    sec=$(gh auth token 2>/dev/null) || sec=""
    for l in "" "$bf" "$cf"; do
      if [ -z "$l" ]; then cur=$title; l="the title"; else cur=$(cat "$d/$l" 2>/dev/null); fi
      [ -n "$cur" ] || continue
      if grep -qE 'gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|xox[bp]-[A-Za-z0-9-]{10,}|-----BEGIN' <<< "$cur"; then   # here-string, not a pipe: pipefail + grep -q leaving early would hide a match
        why="$l carries something shaped like a credential"; break
      fi
      if [ "${#sec}" -ge 10 ]; then case "$cur" in *"$sec"*) why="$l carries the value of a secret (gh auth token)"; break ;; esac; fi
      for line in $(compgen -v); do
        case "$line" in *TOKEN*|*SECRET*|*PASSWORD*|*PASSWD*|*CREDENTIAL*|*WEBHOOK*|*DSN*|*API_KEY*|*_KEY|*_KEY_*|*_PAT|*_PAT_*) ;; *) continue ;; esac
        val=${!line:-}; [ "${#val}" -ge 10 ] || continue
        case "$cur" in *"$val"*) why="$l carries the value of a secret (\$$line)"; break 2 ;; esac
      done
    done
    sec=""; val=""
  fi
  if [ -z "$why" ] && [ "$v" = duplicate ]; then
    if [ "$dup" = "$n" ]; then why="duplicate of itself"; else
      cur=$(gh issue view "$dup" --repo "$repo" --json number,url --jq 'select(.url | test("/issues/[0-9]+$")) | .number' 2>/dev/null)
      [ "$cur" = "$dup" ] || why="duplicate target #$dup is not an issue of $repo"
    fi
  fi
  if [ -z "$why" ] && [ "$v" = bug ] && [ -n "$bf" ]; then
    cur=$(gh issue view "$n" --repo "$repo" --json body --jq .body 2>/dev/null) || return 2
    val=$(tr -d '\r' < "$d/$bf")
    while IFS= read -r line; do
      line=${line%$'\r'}
      case "$line" in "Sentry-Issue:"*) grep -qxF -- "$line" <<< "$val" || why="the new body drops a Sentry-Issue: line" ;; esac
    done <<< "$cur"
    val=""
  fi
  if [ -n "$why" ]; then
    slog "[intake] $repo#$n decision file refused: $why"; mv "$f" "$d/decision.refused" 2>/dev/null; return 1
  fi
  if [ "$v" = bug ] && { [ -n "$title" ] || [ -n "$bf" ]; }; then
    ea=(issue edit "$n" --repo "$repo"); [ -n "$title" ] && ea+=(--title "$title"); [ -n "$bf" ] && ea+=(--body-file "$d/$bf")
    gh "${ea[@]}" >/dev/null 2>&1 || return 2
  fi
  case "$v" in bug|noise)
    while read -r l cur; do   # the helper's "add <label>" lines; user-feedback-intake was already swapped out at the claim
      [ "$l" = add ] || continue
      case "$cur" in
        user-feedback|bug|"$LABEL_PROPOSED"|sentry-noise) adds="$adds${adds:+,}$cur" ;;
        "$LABEL_GO"|"$LABEL_SENTRY_GO") [ "${SENTRY_AUTO_GO:-0}" = 1 ] && adds="$adds${adds:+,}$cur" ;;
      esac
    done <<< "$("$HERE/intake-labels.sh" "$v" sentry 2>/dev/null)"
    # a triaged Sentry bug joins its repo's Sentry goal (config.sh sentry_goal_label); only bugs, never noise
    if [ "$v" = bug ]; then sg=$(sentry_goal_label "$repo"); [ -n "$sg" ] && adds="$adds${adds:+,}$sg"; fi
    [ -n "$adds" ] || return 2
    # #182: one write for the whole set, so agent-go never lands without sentry-auto-go (a label missing in the repo fails
    # the write: nothing is added, the tick retries, and the line below says why)
    # Audit 2026-11-18: the Sentry goal label is optional. A goal label the repo no longer has (renamed "... (done)" when its goal
    # closed) failed this edit every tick and the bug never got agent-go (sales #1508): retry once without it, never without the rest.
    if ! gh issue edit "$n" --repo "$repo" --add-label "$adds" >/dev/null 2>&1; then
      if [ -n "${sg:-}" ] && [ "$v" = bug ] && gh issue edit "$n" --repo "$repo" --add-label "${adds%,"$sg"}" >/dev/null 2>&1; then
        slog "[intake] $repo#$n goal label '$sg' could not be added (missing in the repo? fix sentry_goal_label in config.sh); the other labels were written without it"
      else
        slog "[intake] $repo#$n label write failed ($adds) — retried next tick; every label must exist in the repo"; return 2
      fi
    fi ;;
  esac
  case "$v" in noise|duplicate) gh issue close "$n" --repo "$repo" --reason "not planned" >/dev/null 2>&1 || return 2 ;; esac
  case "$v" in
    bug) marker="**[intake] TRIAGED BUG**" ;; noise) marker="**[intake] NOISE**" ;;
    duplicate) marker="**[intake] DUPLICATE** of #$dup" ;; *) marker="**[intake] BLOCKED**" ;;
  esac
  { printf '%s\n' "$marker"; [ -n "$cf" ] && head -c 6000 "$d/$cf"; } > "$d/.intake-comment.md" 2>/dev/null
  gh issue comment "$n" --repo "$repo" --body-file "$d/.intake-comment.md" >/dev/null 2>&1 || return 2
  mv "$f" "$d/decision.applied" 2>/dev/null
  slog "[intake] $repo#$n decision applied by the supervisor: $v"
  return 0
}
# #678 (replaces #176's agent-go strip): the supervisor, not the intake agent, decides the labels of a Sentry ticket. The agent
# reads attacker-influenced text, so after its run the label state is set from the handoff marker alone, whatever else was
# done to the issue. sentry_label_gate <owner/repo> <issue> [live|deny]. Returns 1 on a failed read or write, else 0. On 1 the
# caller keeps the issue's intake state, so the gate is retried next tick and step 5 skips that one issue meanwhile (its
# intake-*.id is still there); dispatch of every other issue goes on. Only the live call holds the tick's dispatch.
#   SENTRY_AUTO_GO=1: only runs launched as source:sentry ($PIPE/<k>.sentry, which survives the agent removing the label) are
#     gated, so a staff-feedback run costs no call. After the run (no 3rd argument) labels, state and comments are read once:
#       source:sentry is present; fast-lane and user-feedback-needs-spec are absent;
#       allowed = the issue is open and its newest [intake] routing marker is TRIAGED BUG:
#         user-feedback, bug, agent-go and sentry-auto-go present; agent-proposed and user-feedback-intake absent;
#       not allowed: agent-go and sentry-auto-go absent, every other label left alone.
#     `deny` (the run left no marker: release and give-up branches) is the same with allowed forced off, from a labels-only read.
#     #182 stands: an agent-go WITHOUT sentry-auto-go was not written by the supervisor (intake_apply_decision and this gate
#     only ever write the two together; deferred promotion, goal grants and the scan never grant a Sentry ticket); it would launch outside the daily cap, so it is removed and the issue is treated as
#     not allowed (also a hand release made inside the intake window; after intake is done a hand release stands and is
#     never throttled). `live` (the intake process is alive) does that one removal and nothing else: the issue carries
#     agent-in-progress, which step 5 excludes, and the rest waits for the run to end.
#   SENTRY_AUTO_GO not 1 (kill switch): never allowed, live or not. Exactly as before #678: an issue recorded at launch, or
#     carrying source:sentry at this read, loses agent-go (and with it sentry-auto-go); no other label is touched.
# One gh issue edit, none when nothing needs changing; each change is logged (`sentry gate: +a -b`), labels only. A failure is
# logged with release / environment / route=supervisor/sentry-gate (repo, issue number and label names only, never Sentry
# text) and alerted once, through autoretry_alert, when it fails on three consecutive ticks ($PIPE/<k>.gate-fails).
sentry_label_gate() {  # <owner/repo> <issue> [live|deny]
  local k lbls="" j st="" tb="" mode=${3:-} on=0 go=0 sgo=0 allowed=0 add="" rem="" why="" what="" l n ea
  k=$(intake_key "$1" "$2")
  [ "${SENTRY_AUTO_GO:-0}" = 1 ] && on=1
  if [ "$on" = 1 ] && [ ! -e "$PIPE/$k.sentry" ]; then return 0; fi
  if [ "$on" = 1 ] && [ -z "$mode" ]; then
    if j=$(gh issue view "$2" --repo "$1" --json labels,state,comments \
        --jq '([(.labels // [])[].name] | join(" ")), (.state // ""), ([(.comments // [])[].body | split("\n")[0] | select(test("^\\*\\*\\[intake\\] (TRIAGED BUG|TRIAGED IDEA|DUPLICATE|NEEDS INFO|NOISE|BLOCKED)"))] | last // "" | test("^\\*\\*\\[intake\\] TRIAGED BUG"))' 2>/dev/null); then
      { IFS= read -r lbls; IFS= read -r st; IFS= read -r tb; } <<< "$j"
    else what="label read"; fi
  else
    lbls=$(gh issue view "$2" --repo "$1" --json labels --jq '[.labels[].name] | join(" ")' 2>/dev/null) || what="label read"
  fi
  if [ -z "$what" ]; then
    # sentry = recorded at launch (survives the agent removing the label) OR labelled now
    if [ ! -e "$PIPE/$k.sentry" ]; then case " $lbls " in *" source:sentry "*) ;; *) return 0 ;; esac; fi
    case " $lbls " in *" $LABEL_GO "*) go=1 ;; esac
    case " $lbls " in *" $LABEL_SENTRY_GO "*) sgo=1 ;; esac
    if [ "$on" != 1 ]; then
      if [ "$go" = 1 ]; then rem=$LABEL_GO; why="source:sentry carried $LABEL_GO with SENTRY_AUTO_GO=0 — removed"; fi
      [ "$sgo" = 1 ] && rem="$rem${rem:+,}$LABEL_SENTRY_GO"
    elif [ "$go" = 1 ] && [ "$sgo" = 0 ]; then
      rem=$LABEL_GO; why="source:sentry carried $LABEL_GO without $LABEL_SENTRY_GO during intake — removed (it would launch outside the daily cap)"
    elif [ "$mode" != live ]; then
      if [ -z "$mode" ] && [ "$st" = OPEN ] && [ "$tb" = true ]; then allowed=1; fi
      if [ "$allowed" = 1 ]; then
        for l in "$LABEL_FEEDBACK" bug "$LABEL_GO" "$LABEL_SENTRY_GO"; do case " $lbls " in *" $l "*) ;; *) add="$add${add:+,}$l" ;; esac; done
        for l in "$LABEL_PROPOSED" user-feedback-intake; do case " $lbls " in *" $l "*) rem="$rem${rem:+,}$l" ;; esac; done
      elif [ "$go" = 1 ]; then
        rem="$LABEL_GO,$LABEL_SENTRY_GO"; why="the intake run did not end in TRIAGED BUG on an open issue"
      elif [ "$sgo" = 1 ]; then rem=$LABEL_SENTRY_GO; fi
    fi
    if [ "$on" = 1 ] && [ "$mode" != live ]; then
      for l in fast-lane user-feedback-needs-spec; do case " $lbls " in *" $l "*) rem="$rem${rem:+,}$l" ;; esac; done
      case " $lbls " in *" source:sentry "*) ;; *) add="source:sentry${add:+,}$add" ;; esac
    fi
    if [ -z "$add$rem" ]; then rm -f "$PIPE/$k.gate-fails"; return 0; fi
    ea=(issue edit "$2" --repo "$1"); [ -n "$rem" ] && ea+=(--remove-label "$rem"); [ -n "$add" ] && ea+=(--add-label "$add")
    if gh "${ea[@]}" >/dev/null 2>&1; then
      slog "[intake] $1#$2 sentry gate:${add:+ +${add//,/ +}}${rem:+ -${rem//,/ -}}${why:+ ($why)}"
      rm -f "$PIPE/$k.gate-fails"; return 0
    fi
    what="label write${add:+ +${add//,/ +}}${rem:+ -${rem//,/ -}}"
  fi
  n=$(cat "$PIPE/$k.gate-fails" 2>/dev/null) || n=0; case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1)); echo "$n" > "$PIPE/$k.gate-fails"
  slog "[intake] $1#$2 sentry gate failed: $(sw_tags supervisor/sentry-gate) — $what, retried next tick (failure $n in a row)"
  [ "$n" -eq 3 ] && autoretry_alert "$2" "sentry gate $1" sentry-gate
  return 1
}
INTAKE_RE=$(marker_re intake | jq -Rs .)
for idf in "$PIPE"/intake-*.id; do   # runs that have exited: healthy -> clear state; no marker -> recover once, then give up
  [ -e "$idf" ] || break
  k=$(basename "$idf" .id); read -r i_repo i_num < "$idf"; i_path=$(cat "$PIPE/$k.path")
  if kill -0 "$(cat "$PIPE/$k.pid" 2>/dev/null)" 2>/dev/null; then
    sentry_label_gate "$i_repo" "$i_num" live || { launched=1; dispatch_hold=1; }   # live run: an agent-go the supervisor did not write goes before step 5 can dispatch it (also a hand-added one until intake finishes); a failed gate holds dispatch this tick
    continue
  fi
  agents_down_exit "$PIPE/$k.log" "$PIPE/$k.exit"   # #837
  # #186: an exited source:sentry run wrote nothing to GitHub: apply the decision file it left (validated, this issue only) before
  # looking for the marker. Nothing valid to apply leaves no marker, so the run goes down the failed-attempt path below.
  if [ -e "$PIPE/$k.sentry" ]; then intake_apply_decision "$i_repo" "$i_num"; [ $? -eq 2 ] && continue; fi
  # done = a terminal marker (a NEEDS INFO-only run that died before labelling is not done) or the issue already carries user-feedback
  have=$(gh issue view "$i_num" --repo "$i_repo" --json comments,labels \
    --jq "([.comments[].body | split(\"\\n\")[0] | select(test(\"^\\\\*\\\\*\\\\[intake\\\\] (TRIAGED BUG|TRIAGED IDEA|DUPLICATE|NOISE|BLOCKED)\"))] | length) + ([(.labels // [])[].name | select(. == \"user-feedback\")] | length)" 2>/dev/null) || continue
  if [ "${have:-0}" -gt 0 ]; then
    sentry_label_gate "$i_repo" "$i_num" || continue   # #678: the label state follows the marker; a failed gate keeps this issue's state (retried next tick; step 5 skips the issue meanwhile)
    gh issue edit "$i_num" --repo "$i_repo" --remove-label "$LABEL_IN_PROGRESS" >/dev/null 2>&1
    # #186: the supervisor, not the agent, appends the intake.log line (the allow-list has no shell redirection). Same JSON shape as
    # the agent wrote: outcome = the last terminal [intake] marker, lower-case and dashed; labels = the issue's labels now. Best
    # effort: a failed read logs nothing and never holds this branch. The run's body-file directory goes with it.
    rm -rf "$INTAKE_TMP_ROOT/${i_repo//\//_}-$i_num"
    i_rec=$(gh issue view "$i_num" --repo "$i_repo" --json comments,labels --jq "{outcome: ([.comments[].body | split(\"\\n\")[0] | capture(\"^\\\\*\\\\*\\\\[intake\\\\] (?<m>TRIAGED BUG|TRIAGED IDEA|DUPLICATE|NOISE|BLOCKED)\")? | .m] | last // \"unknown\" | ascii_downcase | gsub(\" \"; \"-\")), labels: [(.labels // [])[].name | select(. != \"$LABEL_IN_PROGRESS\")]}" 2>/dev/null) \
      && jq -cn --arg repo "$i_repo" --argjson issue "$i_num" --argjson j "$i_rec" '{repo: $repo, issue: $issue, outcome: $j.outcome, labels: $j.labels}' >> "$LOGDIR/intake.log" 2>/dev/null
    rm -f "$PIPE/$k".{id,pid,path,exit,exit-seen,attempts,sentry,launched-at,transients,retry-after}; slog "[intake] $i_repo#$i_num done"
  elif [ ! -e "$PIPE/$k.exit-seen" ]; then
    touch "$PIPE/$k.exit-seen"   # one grace tick: a slow marker or a lagging gh read must not trigger a recovery run
  elif fb_cls=$(fb_exit_class "$k"); [ "$fb_cls" != failed ]; then
    # #676: a limit or transient exit goes back to the intake queue and is never counted. A source:sentry issue is stripped of
    # an injected agent-go first, exactly as in the give-up branch below (the released issue no longer carries agent-in-progress).
    sentry_label_gate "$i_repo" "$i_num" deny || continue
    fb_release intake "$k" "$i_repo" "$i_num" "$fb_cls" || continue
  elif [ "$(cat "$PIPE/$k.attempts" 2>/dev/null || echo 1)" -lt 2 ]; then
    fb_limit_active && continue   # #676: nothing is launched while the usage-limit stamp is in the future
    [ "$launched" -eq 0 ] && [ "$HAS_CAP" -eq 1 ] || continue
    intake_launch "$i_repo" "$i_path" "$i_num" "Triage $i_repo#$i_num as the intake agent. A previous run exited without posting an [intake] handoff marker: check the issue state with gh, finish the triage if it is incomplete, and post the handoff marker."
    launched=1
  else
    sentry_label_gate "$i_repo" "$i_num" deny || continue   # keep state (no .gaveup) so the next tick retries the gate; step 5 skips the issue meanwhile
    # #676: label first — a failed write keeps the state and is retried next tick, so the issue never ends up parked while it
    # still carries agent-in-progress and no intake label. Then the NOTE, the cycle count and .gaveup (fb_giveup).
    gh issue edit "$i_num" --repo "$i_repo" --remove-label "$LABEL_IN_PROGRESS" --add-label user-feedback-intake >/dev/null 2>&1 \
      || { slog "[intake] $i_repo#$i_num give-up label write failed — retried next tick"; continue; }
    fb_giveup intake "$k" "$i_repo" "$i_num"
  fi
done
if [ "$launched" -eq 0 ] && [ "$HAS_CAP" -eq 1 ] && [ "${#DISPATCH_REPOS[@]}" -gt 0 ] && power_ok && ! fb_limit_active; then
  cutoff=$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=$CLAIM_WINDOW_SECS)).strftime('%Y-%m-%dT%H:%M:%SZ'))")
  for entry in "${DISPATCH_REPOS[@]}"; do
    [ "$launched" -ge 1 ] && break
    owner_repo="${entry%%:*}"; local_path="${entry#*:}"; local_path="${local_path/#\~/$HOME}"
    case "$owner_repo" in */Business-Intelligence) continue ;; esac
    [ -d "$local_path/.git" ] || continue
    for num in $(gh issue list --repo "$owner_repo" --state open --label user-feedback-intake --limit 50 --json number,labels \
        --jq ".[] | select([.labels[].name] | index(\"$LABEL_IN_PROGRESS\") | not) | .number" 2>/dev/null); do
      case "$num" in ''|*[!0-9]*) continue ;; esac
      k=$(intake_key "$owner_repo" "$num"); [ -e "$PIPE/$k.id" ] && continue
      fb_claimable "$k" || continue   # #676: a give-up younger than 6h (or the final one), or a transient wait not over yet
      ts=$(date -u +%FT%TZ)
      gh issue comment "$num" --repo "$owner_repo" --body "**[supervisor] NOTE** claim: $HOST $ts" >/dev/null 2>&1 || continue
      sleep "$CLAIM_SETTLE_SECS"
      winner=$(claim_winner "$local_path" "$num")
      [ "$winner" = "$HOST" ] || { slog "[intake] $owner_repo#$num — lost claim to ${winner:-?}"; continue; }
      gh issue edit "$num" --repo "$owner_repo" --add-label "$LABEL_IN_PROGRESS" --remove-label user-feedback-intake >/dev/null 2>&1
      # #676: a re-claim after a released (limit/transient) run is the same cycle: keep its count and its launch-time sentry record
      [ -e "$PIPE/$k.launched-at" ] || rm -f "$PIPE/$k.attempts" "$PIPE/$k.sentry"
      rm -f "$PIPE/$k.retry-after"
      intake_launch "$owner_repo" "$local_path" "$num" "Triage $owner_repo#$num as the intake agent."
      launched=1; break
    done
  done
fi

tick_mark step3b-intake
# 3c. Spec — PM-only run (#115) for one `user-feedback-needs-spec` idea: claim, swap in agent-in-progress, launch `claude --agent product-manager -p`.
#     Never adds agent-go and never starts an orchestrator. When the PM exits, drop agent-in-progress + needs-spec and add agent-proposed (JP's digest).
#     Any PM routing marker except REJECTED blocks a launch, as do two REJECTED needs-spec (a PM REJECTED needs-spec is how a fix reaches here, and so is a fullstack-developer REJECTED needs-spec sending a fast-lane ticket back for a re-spec) — #835: a PM marker only blocks when posted AFTER the latest REJECTED needs-spec comment; one from before that rejection never counts. State: PIPE/spec-<owner_repo>-<n>.* A run that exits with no PM marker is classified like an intake run (#676, fb_* above): limit / transient exits are released without counting; two failed runs give up, with a NOTE, for 6h (4 cycles at most).
spec_key() { printf 'spec-%s-%s' "${1//\//_}" "$2"; }
spec_pm_markers() {  # <owner/repo> <issue> → PM routing markers other than REJECTED, +1 once two REJECTED needs-spec are on the issue (re-reject loop stop)
  gh issue view "$2" --repo "$1" --json comments 2>/dev/null | spec_pm_markers_json
}
spec_pm_markers_json() {  # same count, from `--json comments` output on stdin (the exit handler reads the comments once); #835: only PM markers after the latest REJECTED needs-spec comment count
  jq --arg re "$(marker_re product-manager)" '(.comments | to_entries) as $ce
    | ([$ce[] | select(.value.body | split("\n") as $l | ($l[0] | test("^\\*\\*\\[(product-manager|fullstack-developer)\\] REJECTED")) and (($l[1] // "") | test("^Reason: needs-spec"))) | .key] | if length > 0 then max else -1 end) as $cut | ([$ce[] | select(.key > $cut) | .value.body | split("\n") | select(.[0] | test($re) and (test("\\] REJECTED") | not))] | length)
    + (if ([.comments[].body | split("\n")] as $c | [$c[] | select((.[0] | test("^\\*\\*\\[(product-manager|fullstack-developer)\\] REJECTED")) and ((.[1] // "") | test("^Reason: needs-spec")))] | length) >= 2 then 1 else 0 end)' 2>/dev/null
}
for idf in "$PIPE"/spec-*.id; do   # exited PM runs: marker posted -> hand the spec to JP; none -> one retry, then park
  [ -e "$idf" ] || break
  k=$(basename "$idf" .id); read -r s_repo s_num < "$idf"
  kill -0 "$(cat "$PIPE/$k.pid" 2>/dev/null)" 2>/dev/null && continue; agents_down_exit "$PIPE/$k.log" "$PIPE/$k.exit"   # #837
  # The PM's last word is a closing REJECTED (e.g. duplicate of #N, found by its pre-spec duplicate check): close, don't retry or propose.
  s_c=$(gh issue view "$s_num" --repo "$s_repo" --json comments 2>/dev/null) || continue
  s_rj=$(printf '%s' "$s_c" | pm_closing_reject)
  if [ -n "$s_rj" ]; then
    gh issue edit "$s_num" --repo "$s_repo" --remove-label "$LABEL_IN_PROGRESS" --remove-label user-feedback-needs-spec >/dev/null 2>&1
    gh issue close "$s_num" --repo "$s_repo" --reason "not planned" >/dev/null 2>&1
    rm -f "$PIPE/$k".{id,pid,path,attempts,exit,launched-at,transients,retry-after}; slog "[spec] $s_repo#$s_num rejected by the PM ($s_rj), closed as not planned"; continue
  fi
  m=$(printf '%s' "$s_c" | spec_pm_markers_json); case "$m" in ''|*[!0-9]*) continue ;; esac   # failed jq: act on nothing, retry next tick
  if [ "$m" != 0 ]; then
    gh issue edit "$s_num" --repo "$s_repo" --remove-label "$LABEL_IN_PROGRESS" --remove-label user-feedback-needs-spec --add-label "$LABEL_PROPOSED" >/dev/null 2>&1
    rm -f "$PIPE/$k".{id,pid,path,attempts,exit,launched-at,transients,retry-after}; slog "[spec] $s_repo#$s_num spec written, moved to $LABEL_PROPOSED"
  else
    fb_cls=$(fb_exit_class "$k"); [ "$fb_cls" = failed ] || { fb_release spec "$k" "$s_repo" "$s_num" "$fb_cls"; continue; }   # #676: a limit or transient exit is released, never counted
    gh issue edit "$s_num" --repo "$s_repo" --remove-label "$LABEL_IN_PROGRESS" >/dev/null 2>&1 || { slog "[spec] $s_repo#$s_num label write failed — release retried next tick"; continue; }; rm -f "$PIPE/$k".{id,pid,path,exit}   # #676: state is kept until agent-in-progress is really off
    [ "$(cat "$PIPE/$k.attempts" 2>/dev/null || echo 1)" -ge 2 ] && fb_giveup spec "$k" "$s_repo" "$s_num"   # #676: NOTE, cycle count, a give-up that expires
  fi
done
if [ "$launched" -eq 0 ] && [ "$HAS_CAP" -eq 1 ] && [ "${#DISPATCH_REPOS[@]}" -gt 0 ] && power_ok && ! fb_limit_active; then
  cutoff=$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=$CLAIM_WINDOW_SECS)).strftime('%Y-%m-%dT%H:%M:%SZ'))")
  for entry in "${DISPATCH_REPOS[@]}"; do
    [ "$launched" -ge 1 ] && break
    owner_repo="${entry%%:*}"; local_path="${entry#*:}"; local_path="${local_path/#\~/$HOME}"
    case "$owner_repo" in */Business-Intelligence) continue ;; esac
    [ -d "$local_path/.git" ] || continue
    for num in $(gh issue list --repo "$owner_repo" --state open --label user-feedback-needs-spec --limit 50 --json number,labels \
        --jq ".[] | select([.labels[].name] | (index(\"$LABEL_IN_PROGRESS\") or index(\"$LABEL_GO\")) | not) | .number" 2>/dev/null); do
      case "$num" in ''|*[!0-9]*) continue ;; esac
      k=$(spec_key "$owner_repo" "$num"); [ -e "$PIPE/$k.id" ] && continue; fb_claimable "$k" || continue   # #676: a give-up younger than 6h (or the final one), or a transient wait not over yet
      [ "$(spec_pm_markers "$owner_repo" "$num")" = 0 ] || continue
      gh issue comment "$num" --repo "$owner_repo" --body "**[supervisor] NOTE** claim: $HOST $(date -u +%FT%TZ)" >/dev/null 2>&1 || continue
      sleep "$CLAIM_SETTLE_SECS"
      winner=$(claim_winner "$local_path" "$num")
      [ "$winner" = "$HOST" ] || { slog "[spec] $owner_repo#$num — lost claim to ${winner:-?}"; continue; }
      gh issue edit "$num" --repo "$owner_repo" --add-label "$LABEL_IN_PROGRESS" >/dev/null 2>&1; rm -f "$PIPE/$k.exit" "$PIPE/$k.retry-after"; date +%s > "$PIPE/$k.launched-at"; printf '\n===== [%s] LAUNCH spec=%s#%s =====\n' "$(date -u +%FT%TZ)" "$owner_repo" "$num" >> "$PIPE/$k.log"   # #676: this run's own exit code; launch epoch; #837: its own log segment
      ( cd "$PIPE" && PIPELINE_ISSUE="$num" PIPELINE_AGENT=product-manager PIPELINE_REPO="$owner_repo" PIPE="$PIPE" CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 \
        nohup $SETSID bash -c 'claude --dangerously-skip-permissions --agent product-manager -p "$1"; echo $? > "$2"' _ \
        "Write the spec for $owner_repo#$num as the product-manager (spec-only run for a user-feedback idea): do not add agent-go; do not file dependency follow-ups on this issue; post your READY marker." "$PIPE/$k.exit" \
        >> "$PIPE/$k.log" 2>&1 9>&- & echo $! > "$PIPE/$k.pid" ) 9>&-   # outer 9>&-: see intake_launch (the waiting copy of this shell held the lock fd)
      echo "$owner_repo $num" > "$PIPE/$k.id"; echo $(( $(cat "$PIPE/$k.attempts" 2>/dev/null || echo 0) + 1 )) > "$PIPE/$k.attempts"
      slog "[spec] $owner_repo#$num launched (attempt $(cat "$PIPE/$k.attempts"))"; launched=1; break
    done
  done
fi

# 3d. Goal step (#195) — moved to the top of the tick (#796), right after the since-sync; only blocker adoption stays here.
# 3d-2. Blocker adoption (#566): the staff-feedback goal's scope takes in a goal-less agent-go blocker of an in-scope ticket by label, no LLM (goal_fb_adopt_blockers). Every 5 min, gh class normal.
if [ "${T_NORMAL:-1}" = 1 ] && gh_tick_due adopt-blockers "${GOAL_ADOPT_SECS:-300}"; then GH_CLASS=normal goal_fb_adopt_blockers >/dev/null 2>&1 || true; fi

tick_mark step3c-spec
# 3e. Promote deferred children (#315) — a ticket filed with the PM deferral NOTE ("approval inherited from <ref> — agent-go deferred:
#     start-gate #N open") gets agent-go once every start-gate is CLOSED as completed or, still open, shipped to the integration branch (#677). Launch permission only: no JP-only gate is answered here.
#     Only deferral NOTEs from OWNER/MEMBER/COLLABORATOR comments count (public repos: outsiders cannot trigger a launch).
#     Never Business-Intelligence, never source:sentry; a gate closed "not planned" is left for JP. Idempotent: the supervisor NOTE stops repeats.
promote_gate_state() {  # <owner/repo> <gate ref owner/repo#N> → open | completed | notplanned | error
  # #677: an open gate that shipped to the integration branch (dep-shipped.sh) is completed too, with exit status 3 (the NOTE says "shipped")
  local g=$2 gr gn st
  gr="${g%#*}"; gn="${g##*#}"
  st=$(gh issue view "$gn" --repo "$gr" --json state,stateReason --jq '[.state, (.stateReason // "")] | join(" ")' 2>/dev/null) || { echo error; return; }
  case "$st" in
    "OPEN "*|"REOPENED "*)
      "$HERE/dep-shipped.sh" "$gr" "$gn" >/dev/null 2>&1 </dev/null
      case $? in 0) echo completed; return 3 ;; 1) echo open ;; *) echo error ;; esac ;;
    "CLOSED COMPLETED") echo completed ;;
    "CLOSED "*) echo notplanned ;;
    *) echo error ;;
  esac
}
promote_deferred() {
  local entry owner_repo line num ref gates g st ok why seen how
  for entry in "${DISPATCH_REPOS[@]}"; do
    owner_repo="${entry%%:*}"
    case "$owner_repo" in */Business-Intelligence) continue ;; esac
    while IFS=$'\t' read -r num ref gates; do
      case "$num" in ''|*[!0-9]*) continue ;; esac
      ok=1; why=""; how=closed
      for g in $gates; do
        how=closed; st=$(promote_gate_state "$owner_repo" "$g"); [ $? -eq 3 ] && how=shipped   # the NOTE names the last gate
        case "$st" in
          completed) ;;
          open) ok=0; break ;;
          notplanned) ok=0; why="start-gate $g closed as not planned, left for JP"; break ;;
          *) ok=0; why="start-gate $g state read failed, will retry"; break ;;
        esac
      done
      if [ "$ok" -ne 1 ]; then
        if [ -n "$why" ]; then
          seen="promote-${owner_repo//\//_}-$num.${why%%,*}"; seen="$PIPE/${seen//[ #\/]/_}"
          [ -e "$seen" ] || { case "$why" in
            *"read failed"*) slog "[promote] $owner_repo#$num — not promoted: $why; $(sw_tags supervisor/promote)"; autoretry_alert "$num" "promote $owner_repo: $why" promote ;;
            *) slog "[promote] $owner_repo#$num — not promoted: $why" ;; esac; : > "$seen"; }
        fi
        continue
      fi
      if gh issue edit "$num" --repo "$owner_repo" --add-label "$LABEL_GO" --remove-label "$LABEL_PROPOSED" >/dev/null 2>&1; then
        gh issue comment "$num" --repo "$owner_repo" --body "**[supervisor] NOTE** approval inherited from $ref — start-gate #${gates##*#} $how" >/dev/null 2>&1 \
          || slog "[promote] $owner_repo#$num — $LABEL_GO added but promotion NOTE post failed"
        rm -f "$PIPE/promote-${owner_repo//\//_}-$num.labelfail"
        slog "[promote] $owner_repo#$num — start-gate(s) $how, added $LABEL_GO (approval inherited from $ref)"
      else
        slog "[promote] $owner_repo#$num — failed to add $LABEL_GO, will retry next tick"
        seen="$PIPE/promote-${owner_repo//\//_}-$num.labelfail"
        [ -e "$seen" ] || { autoretry_alert "$num" "promote $owner_repo: failed to add $LABEL_GO"; : > "$seen"; }
      fi
    done < <(gh issue list --repo "$owner_repo" --state open --limit 100 --json number,body,labels,comments --jq '
        .[] | ([.labels[].name]) as $l
        | select(($l | index("'"$LABEL_GO"'") | not) and ($l | index("'"$LABEL_IN_PROGRESS"'") | not) and ($l | index("source:sentry") | not))
        | select([.comments[].body | split("\n")[0] | select(test("^\\*\\*\\[supervisor\\] NOTE\\*\\* approval inherited from .* — start-gate #[0-9]+ (closed|shipped)$"))] | length == 0)
        | [.comments[] | select((.authorAssociation // "OWNER") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a)) | .body | split("\n")[0] | capture("^\\*\\*\\[product-manager\\] NOTE\\*\\* approval inherited from (?<ref>[^ ]+) — agent-go deferred: start-gate (?<g>[A-Za-z0-9._/-]*#[0-9]+) open$")] as $d
        | select($d | length > 0)
        | ([$d[].g, (.body | [scan("Depends on ([A-Za-z0-9._/-]*#[0-9]+) for starting work") | .[0]][])]
            | map(if startswith("#") then "'"$owner_repo"'" + . else . end) | unique) as $gs
        | [.number, $d[0].ref, ($gs | join(" "))] | @tsv' 2>/dev/null)
  done
}
if [ "${#DISPATCH_REPOS[@]}" -gt 0 ] && gh_tick_due promote-deferred "${GH_PROMOTE_DEFERRED_SECS:-300}"; then promote_deferred; fi

tick_mark step3e-promote-deferred
# 4. Label reconciliation — catch orphaned agent-in-progress labels that have no local state at all
#    (e.g. /tmp was cleared, or a run from another machine died). Only clear if no marker movement for 30+ min.
STALE_LABEL_SECS=1800
if [ "${#DISPATCH_REPOS[@]}" -gt 0 ] && ! tick_soft_over label-reconcile && gh_tick_due label-reconcile "${GH_LABEL_RECONCILE_SECS:-600}"; then   # gh-budget: 30-min staleness window, so every 10 min is enough
  for entry in "${DISPATCH_REPOS[@]}"; do
    owner_repo="${entry%%:*}"; local_path="${entry#*:}"; local_path="${local_path/#\~/$HOME}"
    [ -d "$local_path/.git" ] || continue
    orphans=$(gh issue list --repo "$owner_repo" --state open --label "$LABEL_IN_PROGRESS" --limit 50 --json number --jq '.[].number' 2>/dev/null) || continue
    for num in $orphans; do
      rk=$(run_key "$owner_repo" "$num")
      # Skip if we have a live process or queue entry
      # #208: any local pid file, alive or not, means steps 1/3 own this run
      [ -f "$PIPE/orch-$rk.pid" ] && continue
      [ -f "$QUEUE/orch-$rk.json" ] && continue
      [ -e "$PIPE/$(intake_key "$owner_repo" "$num").id" ] && continue   # an intake run (3b) owns it
      [ -e "$PIPE/spec-${owner_repo//\//_}-$num.id" ] && continue   # a spec run (3c) owns it
      # Check marker staleness — only clear if no movement for STALE_LABEL_SECS
      # Same call also yields the latest "claim: <host>" comment: a claim naming another machine means it owns the run.
      info=$(issue_info_rest "$local_path" "$num") || { slog "[reconcile] $owner_repo#$num — issue read failed: ${info:-no error text}, skipped"; autoretry_alert "$num" "issue read" reconcile; continue; }
      view=$(printf '%s' "$info" | jq -r '((.comments[-1].createdAt // .updatedAt) // ""), ([.comments[] | select(.body | startswith("**[supervisor] NOTE** claim: ")) | {b: .body, t: .createdAt}] | tojson)' 2>/dev/null) || { slog "[reconcile] $owner_repo#$num — issue read failed (unparseable), skipped"; continue; }
      last_comment_age=$(printf '%s\n' "$view" | sed -n 1p)
      claim_host=$(printf '%s\n' "$view" | sed -n 2p | claim_foreign_owner "$HOST")   # #587: shared ownership rule (label is on here)
      [ -n "$claim_host" ] && [ "$claim_host" != "$HOST" ] && continue
      [ -n "$last_comment_age" ] || continue   # #326: no timestamp to judge staleness by — never clear on a blind read
      comment_epoch=$(to_epoch "$last_comment_age")
      age=$(( $(date +%s) - comment_epoch ))
      [ "$age" -lt "$STALE_LABEL_SECS" ] && continue
      (cd "$local_path" && gh issue edit "$num" --remove-label "$LABEL_IN_PROGRESS" >/dev/null 2>&1) && \
        slog "[reconcile] $owner_repo#$num — cleared orphaned $LABEL_IN_PROGRESS (no local state, marker stale ${age}s)"
    done
  done
fi

tick_mark step4-label-reconcile
# 5 (was 4). Shared dispatch — one agent-go issue per tick, claimed before launch so two machines never take the same one.
# JP (2026-10-18): only the goal-based pipeline launches work; SHARED_DISPATCH_ENABLED=0 turns this whole step off for
# ordinary agent-go tickets. Exception (JP 2026-10-19): a ticket labeled user-feedback (staff-reported bug/idea) still
# dispatches even then — feedback bugs must keep auto-fixing regardless of goal-gating.
# #714: also runs when the drain took this tick's slot or no slot is free (only a failed sentry gate, or a launch by an
# earlier step, still holds it); launcher.sh queues the claimed ticket when it finds no capacity, stamping queued_at.
dispatched=0
if { [ "$launched" -eq 0 ] || { [ "$drain_launched" -eq 1 ] && [ "$dispatch_hold" -eq 0 ]; }; } && [ "${#DISPATCH_REPOS[@]}" -gt 0 ]; then
  if ! power_ok; then
    slog "[dispatch] skipped — on battery power"
  else
    if [ "${SHARED_DISPATCH_ENABLED:-1}" = 1 ]; then
      dispatch_feedback_only=0
    else
      dispatch_feedback_only=1
      slog "[dispatch] SHARED_DISPATCH_ENABLED=0 — restricting this tick to $LABEL_FEEDBACK tickets"
    fi
    now_epoch=$(date +%s)
    cutoff=$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=$CLAIM_WINDOW_SECS)).strftime('%Y-%m-%dT%H:%M:%SZ'))")
    goal_skip_json=$( { goal_live_labels; goal_queued_labels; goal_foreign_labels; } 2>/dev/null | jq -Rsc 'split("\n") | map(select(length > 0))' 2>/dev/null) || goal_skip_json='[]'
    # GOAL_SERIAL=1 spread: read the slot holder from the registry once per tick (goal_slot_spread_nums runs per repo, in a subshell)
    if [ "$dispatch_feedback_only" -eq 1 ] && goal_serial && [ -s "$PIPE/goal-slot-scope" ]; then
      GOAL_SPREAD_HOLDER=$(goal_slot_holder fresh 2>/dev/null) || GOAL_SPREAD_HOLDER=""
    fi
    [ -n "$goal_skip_json" ] || goal_skip_json='[]'
    for entry in "${DISPATCH_REPOS[@]}"; do
      [ "$dispatched" -ge 1 ] && break
      owner_repo="${entry%%:*}"; local_path="${entry#*:}"; local_path="${local_path/#\~/$HOME}"
      if [ ! -d "$local_path/.git" ]; then slog "[dispatch] $owner_repo — no local checkout at $local_path, skipping"; continue; fi
      # #320: a ticket carrying the label of a goal whose lead is live on THIS host is the lead's to dispatch; tickets in no goal,
      # and goal tickets whose lead is not live (fallback), stay dispatched here. A goal still queued has not started: its tickets wait.
      # Spread: with the default `hosts: both`, a goal whose lead is on the other host is dispatched here too (the claim comment keeps
      # a ticket on one host); a goal confined with `hosts: mac|vm` to the other host is skipped (goal_foreign_labels).
      # #247 begin
      # Release order (#247): in-progress dropped server-side before the cap (and again in jq), then sort by milestone
      # vX.Y.Z numerically asc, then issue number asc; no / staging / non-version / malformed milestone last (#247).
      # A failed listing or sort is logged with release/environment/route tags and alerted via notify_engineering (#247).
      rq_err=$(mktemp); rq_tags="release=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --short HEAD 2>/dev/null || echo unknown) environment=${HOST} route=dispatch-order"
      dispatch_search="-label:\"$LABEL_IN_PROGRESS\""
      # GOAL_SERIAL=1 (one goal for both hosts): the active goal's own tickets are dispatched here too when its lead runs on the
      # other host, even with SHARED_DISPATCH_ENABLED=0, so that goal uses both machines (goal_slot_spread_nums; [] otherwise)
      spread_json='[]'; spread_sel=""
      if [ "$dispatch_feedback_only" -eq 1 ]; then
        spread_json=$(goal_slot_spread_nums "$owner_repo" 2>/dev/null) || spread_json='[]'
        [ -n "$spread_json" ] || spread_json='[]'
      fi
      if [ "$spread_json" != '[]' ]; then
        spread_sel="| select(([.labels[].name] | index(\"$LABEL_FEEDBACK\")) or (.number as \$n | $spread_json | any(.[]; . == \$n)))"
      elif [ "$dispatch_feedback_only" -eq 1 ]; then
        dispatch_search="$dispatch_search label:\"$LABEL_FEEDBACK\""
      fi
      # Backlog priority (JP's drag-and-reorder on the status page, status-page section "Backlog priority"):
      # a per-repo rank map {"<issue>": <rank>} sliced from $PIPE/backlog-priority.json (backlog-priority.sh
      # pull keeps it fresh; reconcile-status.sh calls it). Any read/parse failure — missing file, corrupt
      # JSON, no entries for this repo — falls back to {}, so dispatch for this repo is never aborted by a
      # bad store. The map only ever reorders non-goal tickets among themselves (skills/orchestrate/lib/backlog-sort.jq).
      prio_json='{}'
      if [ -s "$PIPE/backlog-priority.json" ]; then
        prio_json=$(jq -c --arg r "$owner_repo#" \
          '[to_entries[] | select(.key | startswith($r)) | {key: (.key | ltrimstr($r)), value}] | from_entries' \
          "$PIPE/backlog-priority.json" 2>/dev/null) || prio_json='{}'
        case "$prio_json" in ''|null) prio_json='{}' ;; esac
      fi
      # #182: the same listing also says which candidates carry sentry-auto-go (.s), so the daily launch cap below costs
      # no extra GitHub read; cand_json keeps the sorted objects, sentry_cands the numbers of the labelled ones.
      cand_json=$(gh issue list --repo "$owner_repo" --state open --label "$LABEL_GO" --limit 500 \
        --search "$dispatch_search" --json number,labels,milestone,body \
        --jq "[.[] | select([.labels[].name] | index(\"$LABEL_IN_PROGRESS\") | not) | select(([.labels[].name] | map(. as \$l | $goal_skip_json | index(\$l)) | any(. != null)) | not) $spread_sel]
          | map(. as \$i | ((((\$i.milestone.title? // \"\") | tostring) | capture(\"^v(?<a>[0-9]+)\\\\.(?<b>[0-9]+)\\\\.(?<c>[0-9]+)\")) // null) as \$v
            | (try ((\$i.body // \"\") | tostring | [match(\"(?:^|\\n)[ \\t]*Events:[ \\t]*(?<e>[0-9]{1,9})[ \\t]+Users:[ \\t]*(?<u>[0-9]{1,9})(?![0-9])(?:[ \\t]+First seen:[ \\t]*(?<f>[0-9]{4}-[0-9]{2}-[0-9]{2}))?\"; \"g\")] | last | .captures | map({(.name): .string}) | add) catch null) as \$m
            | {n: \$i.number, g: ((\$i.labels // []) | any(.name // \"\" | test(\"^goal: \"))), s: ((\$i.labels // []) | any(.name // \"\" | . == \"$LABEL_SENTRY_GO\")), x: ((\$i.labels // []) | any(.name // \"\" | . == \"$LABEL_CI_CRITICAL\")), e: (try ((\$m.e // \"0\") | tonumber) catch 0), u: (try ((\$m.u // \"0\") | tonumber) catch 0), f: (\$m.f // \"\"), k: (if \$v then [0, (\$v.a|tonumber), (\$v.b|tonumber), (\$v.c|tonumber), \$i.number] else [1, 0, 0, 0, \$i.number] end)})
          | sort_by(.k)" 2>"$rq_err") \
        && candidates=$(printf '%s' "$cand_json" | jq --argjson prio "$prio_json" -f "$HERE/lib/backlog-sort.jq" 2>>"$rq_err") \
        && { # #761: impact-rank the sentry-auto-go slots among themselves (lib/sentry-rank.jq; ci-critical first, overrides the
             # backlog priority store among Sentry tickets); any failure keeps the unranked order. Counts come from the
             # `Events: N   Users: M` stats line only (line-anchored, last one), never from free text mid-line.
             sr_order=$(printf '%s\n' "$candidates" | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber)' 2>/dev/null) \
               && sr_ranked=$(printf '%s' "$cand_json" | jq -r --argjson order "$sr_order" -f "$HERE/lib/sentry-rank.jq" 2>/dev/null) \
               && [ -n "$sr_ranked" ] && candidates=$sr_ranked
             true; } \
        && sentry_cands=$(printf '%s' "$cand_json" | jq -r '[.[] | select(.s) | .n | tostring] | join(" ")' 2>>"$rq_err") \
        && sentry_exempt=$(printf '%s' "$cand_json" | jq -r '[.[] | select(.s and .x) | .n | tostring] | join(" ")' 2>>"$rq_err") || {
        slog "[dispatch] $owner_repo — listing or release sort failed ($rq_tags): $(head -c 300 "$rq_err" | tr '\n' ' ')"
        notify_engineering 0 ":warning:" "dispatch listing/sort failed for $owner_repo ($rq_tags)" "$owner_repo"; rm -f "$rq_err"; continue; }
      rm -f "$rq_err"
      cand_n=$(printf '%s\n' "$candidates" | grep -c '[0-9]')
      [ "$cand_n" -ge 500 ] && slog "[dispatch] $owner_repo — candidate list reached the 500 cap; later tickets are not visible this tick"
      # #247 end
      # #182 begin
      sentry_gate=""   # this repo's cap decision, made at its first sentry-auto-go candidate: 0 launch, 3 capped, 1 log unreadable
      sentry_held_set=0   # #781: 1 once this tick wrote the repo's cap-hold file (the status page's list of held tickets)
      # #182 end
      for num in $candidates; do
        rk=$(run_key "$owner_repo" "$num")
        # local state: alive or queued here → not a candidate
        if [ -f "$PIPE/orch-$rk.pid" ] && kill -0 "$(cat "$PIPE/orch-$rk.pid")" 2>/dev/null; then continue; fi
        [ -f "$QUEUE/orch-$rk.json" ] && continue
        # #678: an intake run (3b) still owns it here: alive, or exited with its label gate not through yet (a failed gate keeps the
        # state and is retried every tick). Only this issue waits; a failed gate no longer holds the whole step.
        [ -e "$PIPE/$(intake_key "$owner_repo" "$num").id" ] && continue

        # #182 begin
        # Daily launch cap for automatically released Sentry tickets: a sentry-auto-go candidate is skipped this tick,
        # before any claim comment, while the repo's launches of the last 24 h ($PIPE/sentry-launches.log, local) are at
        # or above SENTRY_AUTO_GO_DAILY_CAP. Labels stay as they are, so it launches when the window frees; other
        # candidates go on. Decided once per repo per tick (one slog line); an unreadable log fails closed the same way
        # (logged and alerted by sentry_cap_gate). launcher.sh re-checks and appends the launch line; it is told the
        # label through SENTRY_CAP_LABELLED so it does not read it again.
        export SENTRY_CAP_LABELLED=0 SENTRY_CAP_EXEMPT=0
        case " $sentry_cands " in *" $num "*)
          SENTRY_CAP_LABELLED=1
          # #781: a ci-critical candidate is exempt: no gate, so it neither reads, sets nor is blocked by the cached
          # decision (a normal ticket after it still meets the cap) and an unreadable launch log cannot hold it.
          case " $sentry_exempt " in *" $num "*) SENTRY_CAP_EXEMPT=1; slog "[dispatch] $owner_repo#$num — ci-critical, exempt from the sentry launch cap" ;; esac
          if [ "$SENTRY_CAP_EXEMPT" != 1 ] && [ -z "$sentry_gate" ]; then
            sentry_gate=0; sentry_cap_gate "$owner_repo" "$num" || sentry_gate=$?
            if [ "$sentry_gate" = 3 ]; then
              slog "[dispatch] $owner_repo#$num — sentry launch cap reached ($SENTRY_CAP_N/$SENTRY_CAP_MAX in 24h), sentry-auto-go tickets of this repo wait (labels untouched)"
              # #781: the waiting tickets for the status page (the non-exempt sentry-auto-go candidates; the page recounts the window itself)
              sentry_held_list=""
              for _h in $sentry_cands; do
                case " $sentry_exempt " in *" $_h "*) ;; *) sentry_held_list="$sentry_held_list $_h" ;; esac
              done
              # shellcheck disable=SC2086
              sentry_cap_held_write "$owner_repo" $sentry_held_list && sentry_held_set=1
            fi
            # #688: a pass only because this ticket is already counted says nothing about the repo's window: not cached for the next candidate
            if [ "${SENTRY_CAP_COUNTED:-0}" = 1 ]; then sentry_gate=""; sentry_pass=1; fi
          fi
          if [ "$SENTRY_CAP_EXEMPT" != 1 ]; then
            [ "$sentry_gate" = 0 ] || [ "${sentry_pass:-0}" = 1 ] || continue
            sentry_pass=0
          fi ;;
        esac
        # #182 end
        ts=$(date -u +%FT%TZ)
        (cd "$local_path" && gh issue comment "$num" --body "**[supervisor] NOTE** claim: $HOST $ts" >/dev/null 2>&1) || { slog "[dispatch] $owner_repo#$num — claim comment failed"; continue; }
        sleep "$CLAIM_SETTLE_SECS"
        winner=$(claim_winner "$local_path" "$num")
        if [ "$winner" != "$HOST" ]; then
          slog "[dispatch] $owner_repo#$num — lost claim to ${winner:-?}"
          continue
        fi
        # Won: a re-dispatch is JP's explicit "go again", so clear local tombstones like a manual launch does.
        rm -f "$PIPE/orch-$rk".{stopped,held,done,closed,marker,milestone,alert,label-cleared,label-clear-tried,startgate,jp-reminded} "$PIPE/orch-$rk.restarts"
        dispatch_reason=agent-go
        { [ "$HAS_CAP" -ne 1 ] || [ "$drain_launched" -eq 1 ]; } && dispatch_reason=agent-go-queue   # #714: queue it, never launch ahead of the line
        out=$(LAUNCH_REASON=$dispatch_reason "$(dirname "${BASH_SOURCE[0]}")/launcher.sh" --force "$local_path" "$num" 2>&1 | tail -1)
        slog "[dispatch] $owner_repo#$num — claimed by $HOST, candidates=$cand_n, $out"
        launched=1; dispatched=1
        break
      done
      # #182 begin
      unset SENTRY_CAP_LABELLED SENTRY_CAP_EXEMPT   # meant for the launch above only: nothing started later in the tick may inherit it
      [ "$sentry_held_set" = 1 ] || sentry_cap_held_clear "$owner_repo"   # #781: no cap hold seen this tick, nothing to show
      # #182 end
    done
  fi
fi

fi   # T_NORMAL (gh-budget)

# 6. Slack reply bridge — handled by openclaw's native Slack event routing (agent "pipeline-bridge"
#    in ~/.openclaw/agents/, binding in openclaw.json for #engineering, requireMention: true), not
#    by this supervisor tick. The relay's own logic is two tracked files in this repo:
#    skills/orchestrate/pipeline-bridge-dispatch.sh (deterministic resolve + agent-go dispatch) and
#    skills/orchestrate/pipeline-bridge-prompt.md (the relay's instructions — manually installed to
#    ~/.openclaw/agents/pipeline-bridge/agent/IDENTITY.md, outside this repo; see README.md).

tick_mark step5-dispatch
gh_class optional
# 7. Status reconcile (issue #51) — refresh every listed ticket from GitHub (closed -> Completed, latest marker).
#    Throttled inside the script (600 s/host); backgrounded with fd 9 closed like report_status_async, so a slow
#    or failing pass never delays or fails the tick.
[ "$T_OPT" = 1 ] && { ( "$HERE/reconcile-status.sh" >/dev/null 2>&1 & ) 9>&- || true; }

# 8. PM Slack DM poll (issue #117) — copy JP's DM replies onto the tickets the delivery-lead asked about.
#    No-op unless PM_SLACK_BOT_TOKEN is set on this host; backgrounded with fd 9 closed so it never delays or fails the tick.
( "$HERE/pm-slack.sh" poll >/dev/null 2>&1 & ) 9>&- || true

# 9. Stale-work digest (#491) — stale agent-go, stuck ci_red/ci_pending/merge_conflict holds, disk pressure,
#    feedback tickets with no owner (#676, plus one #engineering message per repo per day).
#    Read-only observability, logged (never acted on); throttled internally to once per 600 s. Runs last, after
#    dispatch, so it never delays or blocks a launch decision made earlier in this tick.
[ "$T_OPT" = 1 ] && ! tick_soft_over stale-digest && { stale_work_digest || true; }

# #773 AC8: what this tick cost in GitHub calls (call-log delta since gh_tick_mark; background reconcile / PM poll calls land in the next one)
[ "$GH_BUDGET_ENABLED" = 1 ] && slog "[gh-calls] tick $(gh_tick_summary)"
exec 9>&- 2>/dev/null
