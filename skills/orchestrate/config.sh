#!/bin/bash
# Shared pipeline defaults, sourced by launcher.sh and supervisor.sh.
# Per-machine overrides (DISPATCH_REPOS, caps) go in ~/.claude/pipeline/config.local.sh — untracked, no secrets here.

# Run state is durable (#332): /tmp is emptied by a reboot, which orphaned in-flight runs (2026-10-16). Same default in stage-run.sh,
# hooks/require-handoff-marker.sh and install.sh. PIPE_DEFAULTED gates the one-time move below (an explicit PIPE is never moved).
PIPE_DEFAULTED=0; [ -n "${PIPE:-}" ] || PIPE_DEFAULTED=1
PIPE="${PIPE:-$HOME/.claude/pipeline/state}"
QUEUE="${QUEUE:-$PIPE/queue}"
LOGDIR="${LOGDIR:-$HOME/logs/pipeline}"

LABEL_PROPOSED="agent-proposed"     # hourly scan (VM) marks new issues
LABEL_GO="agent-go"                 # JP: launch this anywhere — consumed at launch
LABEL_IN_PROGRESS="agent-in-progress"  # an orchestrator owns this issue on some machine; removed when terminal/held
LABEL_FEEDBACK="user-feedback"      # a bug/idea that started as staff feedback — always auto-dispatched, even when SHARED_DISPATCH_ENABLED=0 (JP 2026-10-19)
LABEL_SENTRY_GO="sentry-auto-go"    # a Sentry bug released automatically (SENTRY_AUTO_GO=1) — counted against SENTRY_AUTO_GO_DAILY_CAP (#182); never on a hand-released ticket
LABEL_CI_CRITICAL="ci-critical"     # a CI/release-pipeline fix that must not queue behind error triage (#781): a sentry-auto-go ticket carrying it is exempt from SENTRY_AUTO_GO_DAILY_CAP; on any other ticket it changes nothing
# sentry_goal_label <owner/repo> -> the Sentry goal label a triaged Sentry bug is added to in that repo (prints nothing for
# any other repo). Intake adds it so new Sentry tickets join the Sentry goal automatically, and no other goal.
sentry_goal_label() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    benjis-plants/benjis-ops-tool) printf '%s\n' "goal: Ops Sentry goal" ;;
    benjis-plants/benjis-sales-tool) printf '%s\n' "goal: Sales Sentry goal" ;;
  esac
}

MAX_CONCURRENT=3
MAX_CLAUDE_PROCS=10                         # orchestrator pre-dispatch gate ceiling: counts pipeline-launched claude processes (orchestrators, their stages, delivery-lead goal runs and supervisor-launched intake/product-manager runs, minus the caller; a rough bound). must stay ≥ 3 × (1 + 2 stages) − 1 + MAX_GOALS — raise it whenever MAX_CONCURRENT or MAX_GOALS is raised.
MEM_FLOOR_MB=1200
# Queue drain (supervisor step 2, audit 2026-11-18): at most this many queued runs start per tick; each one after the first
# needs a free slot and MEM_FLOOR_MB + DRAIN_MEM_PER_LAUNCH_MB x (launches already made this tick) free memory (a run that
# just started has not taken its memory yet; ~1190 MB per orchestrator + stage, measured 2026-09-21). 1 = the old one per tick.
DRAIN_MAX_PER_TICK=3
DRAIN_MEM_PER_LAUNCH_MB=1200
MAX_NO_PROGRESS=3
MAX_TOTAL=6
BACKOFF=(120 300 900 1800)
MIN_RUN_SECS=180                            # shorter runs are transient (rate limit, OOM, API error)
TRANSIENT_BACKOFF=(300 600 1200 1800 3600)
RATE_LIMIT_BACKOFF_SECS=3600                # weekly/unrecognised usage limit: wait this long before the restart, not counted toward stalled
GRACE_PERIOD_SECS=1200                      # BLOCKED younger than this may be a subagent race — wait
JP_GATE_REMIND_SECS=86400                   # a run parked "waiting on JP" this long gets one #engineering reminder per hold (#677)

# Intake agent (#114): 1 = a triaged bug gets agent-go directly (default since #115); 0 = bug gets agent-proposed instead
INTAKE_AUTO_GO=1
# Intake / spec retry (#676): a run that exits with no handoff marker is classified. A usage-limit exit never counts and never
# gives up (nothing is launched by steps 3b/3c until the stamp passes: this long for a monthly spend limit, RATE_LIMIT_BACKOFF_SECS
# otherwise); a transient exit (non-zero or no exit code) is released without counting, up to INTAKE_MAX_TRANSIENT per cycle,
# after the next TRANSIENT_BACKOFF wait; a give-up expires after INTAKE_GAVEUP_RETRY_SECS, INTAKE_MAX_GIVEUPS cycles in total.
INTAKE_LIMIT_BACKOFF_SPEND_SECS=21600
INTAKE_MAX_TRANSIENT=3
INTAKE_GAVEUP_RETRY_SECS=21600
INTAKE_MAX_GIVEUPS=4
# Sentry-sourced bugs (#176): never follow INTAKE_AUTO_GO. 1 = a triaged Sentry bug goes straight to the fix pipeline
# (agent-go; the default since #678); 0 = agent-proposed for JP (his digest). The supervisor, not the intake agent, sets the
# labels of a Sentry ticket (intake_apply_decision writes them, sentry_label_gate enforces them from the handoff marker).
# Kill switch: SENTRY_AUTO_GO=0 in ~/.claude/pipeline/config.local.sh. Worst-case spend per app per day =
# SENTRY_AUTO_GO_DAILY_CAP x COST_CEILING_USD (below).
SENTRY_AUTO_GO=1
# Daily launch cap for automatically released Sentry tickets (#182). With SENTRY_AUTO_GO=1 the label helper adds
# LABEL_SENTRY_GO next to agent-go; at most this many tickets carrying it are launched per repo in any rolling 24 h
# (launcher.sh refuses with exit 3, supervisor step 5 leaves the ticket queued). Worst-case spend = cap x
# COST_CEILING_USD per app per day: 10 x $40 = $400. The count is this host's own $PIPE/sentry-launches.log (no GitHub
# call), so two dispatching hosts each allow the cap. 0 = no automatic Sentry launch. A ticket JP releases by hand (after
# intake is done) never carries the label and is never throttled; SENTRY_CAP_BYPASS=1 in the environment lets one hand
# launch through. The cap bounds new tickets: any relaunch of a ticket that already launched in the window (an
# automatic restart, a queue drain, or a hand / delivery-lead relaunch through launcher.sh) is neither refused nor counted
# again (COST_CEILING_USD bounds what one ticket can spend across its restarts). A ticket that also carries
# LABEL_CI_CRITICAL (#781) is exempt: it launches with the cap full, is not counted (its log line ends in `exempt`), and an
# unreadable launch log does not block it; the label is the only test, and only on a sentry-auto-go ticket.
# When more are queued than the cap frees, supervisor step 5 launches them by impact (#761, lib/sentry-rank.jq): users, then
# events, then older first-seen.
SENTRY_AUTO_GO_DAILY_CAP=10

# Shared dispatch: "owner/repo:/local/checkout" entries. Empty = this machine never dispatches from labels.
DISPATCH_REPOS=()
# JP (2026-10-18): only the goal-based pipeline (deliver.sh / delivery-lead) should launch work; a bare agent-go
# ticket with no goal must not auto-run. 0 = supervisor step 5 (shared dispatch) never claims or launches a ticket,
# whatever DISPATCH_REPOS says; a goal's own dispatch (goal_launch, the delivery lead's hand-launches) is unaffected.
# A hand launch (launcher.sh <repo> <issue>, run by JP or an agent he points at it) still works either way.
SHARED_DISPATCH_ENABLED=${SHARED_DISPATCH_ENABLED:-1}
# Scanned by scan-backlog.sh, never dispatched. "owner/repo" entries; a ":path" suffix is tolerated and ignored.
SCAN_ONLY_REPOS=()
CLAIM_SETTLE_SECS=${PIPELINE_TEST_CLAIM_SETTLE_SECS:-15}  # (test-only override) wait after posting a claim before checking who was first
CLAIM_WINDOW_SECS=600      # claims older than this are ignored

# Log rotation (rotate-logs.sh, issue #141) and the per-ticket cost ceiling (stage-run.sh)
ROTATE_MIN_BYTES=1048576   # rotate supervisor.log / report-status.log / runs.jsonl when larger than this
ROTATE_KEEP=12             # rotations kept per log
RUNS_KEEP_DAYS=14          # runs.jsonl lines newer than this stay in the live file
COST_CEILING_USD=40        # refuse a new fix-cycle developer/test-writer stage once a ticket's logged cost passes this; 0 = off

# Goal-bound delivery lead (#193): the agent deliver.sh launches (claude-agents#192 flips the default) and the repo that
# hosts the goal registry issues (label delivery-goal) — one registry for every goal, whatever repo the goal is on.
GOAL_AGENT=project-manager   # deprecated alias of delivery-lead (#192); default flip is a follow-up, goal tests pin this value
GOAL_REGISTRY_REPO=jpmoya/claude-agents
# Supervisor goal step (#195)
MAX_GOALS=2                 # goal (delivery-lead) pids alive at once on this host; not counted in count_running (with GOAL_SERIAL=1 the one goal plus any feedback goals)
GOAL_CYCLE_SECS=1200        # a cleanly ended cycle is relaunched only this long after its launch
GOAL_SYNC_SECS=300          # registry sync + live-goal re-evaluation throttle, per host
# Supervisor tick wall budget (#796). Soft: past TICK_BUDGET_SECS only the pure housekeeping (label reconcile, stale-work digest) is
# skipped this tick and logged; every stage that starts or restarts work (restart, drain, intake, spec, promotion, dispatch) always runs. Hard: past
# TICK_HARD_SECS a watchdog stops the tick cleanly (lock released) so a stuck tick never sits on the lock for 20+ minutes.
# A host without flock reclaims a tick lock older than max(10 min, TICK_HARD_SECS + 2 min), so a stopped tick never overlaps the next one. 0 turns either limit off.
TICK_BUDGET_SECS=${TICK_BUDGET_SECS:-480}
TICK_HARD_SECS=${TICK_HARD_SECS:-840}
# The background worktree sweep (0b) gets its own time budget so it can never run long (#796).
WORKTREE_SWEEP_BUDGET_SECS=${WORKTREE_SWEEP_BUDGET_SECS:-240}
GOAL_MAX_NO_PROGRESS=3      # relaunch decisions with an unchanged scope snapshot before a goal is parked
GOAL_MAX_LAUNCH_FAILS=3     # consecutive attempts that never got to work (launch error / exit < MIN_RUN_SECS) before a goal is parked (#514)
# One goal at a time (JP 2026-10-30): 1 = a single goal slot for BOTH hosts. A queued goal starts only when no other goal is
# active anywhere (registry state), a goal coming back from held / waiting on JP goes back to the queue instead of
# relaunching, an extra active goal (a --now / resume hand launch, or a goal already running when this was switched on)
# finishes its current cycle and then returns to the queue, and the other host dispatches the one active goal's agent-go
# tickets even with SHARED_DISPATCH_ENABLED=0. 0 = the old behaviour: up to MAX_GOALS leads per host, no cross-host spread
# while shared dispatch is off. Revert = set 0 here and sync both hosts (a per-host override splits the guarantee).
GOAL_SERIAL=${GOAL_SERIAL:-1}
# 0 = a running standing feedback goal (owner/repo:feedback) never holds the slot (it starts in its queue turn, then runs
# beside the one goal and is never sent back to the queue); 1 = feedback goals take the slot like any goal.
GOAL_SERIAL_FEEDBACK=${GOAL_SERIAL_FEEDBACK:-0}

# Supervisor stale-work digest (#491): pure observability, logged/alerted, never acted on automatically.
STALE_WORK_HOURS=4

# gh token scopes (gh-scope.sh): the scopes this host's gh token must hold; a missing one raises ONE alert per outage (alert file, Slack, status page).
# A host meant to lack one (no project mirror) overrides this in config.local.sh. GH_SCOPE_CHECK_ENABLED=0 turns the check off.
GH_REQUIRED_SCOPES=${GH_REQUIRED_SCOPES:-repo workflow project read:org}
GH_SCOPE_CHECK_ENABLED=${GH_SCOPE_CHECK_ENABLED:-1}

# Host cannot run agents (#837, pipeline-lib.sh agents_down_*): `claude auth status` every tick, failed-run logs, and while an
# alert stands one minimal probe run per AGENTS_DOWN_PROBE_SECS. AGENTS_DOWN_CHECK_ENABLED=0 turns it off.
AGENTS_DOWN_CHECK_ENABLED=${AGENTS_DOWN_CHECK_ENABLED:-1}
AGENTS_DOWN_PROBE_SECS=${AGENTS_DOWN_PROBE_SECS:-900}
AGENTS_DOWN_PROBE_MODEL=${AGENTS_DOWN_PROBE_MODEL:-haiku}
AGENTS_DOWN_STATUS_TIMEOUT_SECS=${AGENTS_DOWN_STATUS_TIMEOUT_SECS:-30}
AGENTS_DOWN_PROBE_TIMEOUT_SECS=${AGENTS_DOWN_PROBE_TIMEOUT_SECS:-90}

[ -f "$HOME/.claude/pipeline/config.local.sh" ] && source "$HOME/.claude/pipeline/config.local.sh"

# #660: this default itself is set unconditionally below (plain `:-`, after config.local.sh is
# sourced: a host that already set it, either value, keeps that value; only an UNSET var gets
# defaulted here) — but it only has any EFFECT once a host has also opted into the CI queue
# collector itself (CI_QUEUE_COLLECT_ENABLED=1, set by that host's own config.local.sh above): the
# live duration/health metrics pull is opt-OUT, not opt-in, of that already-enabled collector. A
# host sets CI_QUEUE_METRICS_ENABLED=0 in its own config.local.sh to keep the collector's
# queue-depth half without the metrics half. report-status.sh forwards whatever this resolves to
# onto the collector's own launch line (same explicit-env pattern as its other vars) — see that
# script's CI_QUEUE_COLLECT_ENABLED gate.
CI_QUEUE_METRICS_ENABLED=${CI_QUEUE_METRICS_ENABLED:-1}

# #645: the test harness's hard-disable of #643's CI queue collector must survive a real host
# config.local.sh (sourced just above) turning it back on — run-tests.sh exports
# CI_QUEUE_COLLECT_TEST_DISABLE=1 (a marker config.local.sh has no reason to ever set) and nothing
# sourced after this line can re-enable report-status.sh's gh/GitHub API calls. Set AFTER the host
# override, same pattern as DIRECT_ROUTE_REPOS below.
[ "${CI_QUEUE_COLLECT_TEST_DISABLE:-0}" != "1" ] || CI_QUEUE_COLLECT_ENABLED=0

# #778: status-page-deploy.sh (wrangler deploy of status-page/ from the supervisor tick) is off by default and enabled on exactly one host in its
# config.local.sh. Same structural guarantee for the suites: run-tests.sh exports STATUS_PAGE_DEPLOY_TEST_DISABLE=1 and no host config can win.
[ "${STATUS_PAGE_DEPLOY_TEST_DISABLE:-0}" != "1" ] || STATUS_PAGE_DEPLOY_ENABLED=0
# Pending PRs tab: push-pending-prs.sh (live `gh pr list` calls + a POST to the status page) is off by default and enabled on exactly one
# host. Same structural guarantee: run-tests.sh exports PENDING_PRS_PUSH_TEST_DISABLE=1 and no host config can win.
[ "${PENDING_PRS_PUSH_TEST_DISABLE:-0}" != "1" ] || PENDING_PRS_PUSH_ENABLED=0
# #897: the supervisor's orphan sweep (proc-reap.py --sweep, signals real processes of this user) is on by default
# (ORPHAN_REAP_ENABLED=0 in config.local.sh turns it off; ORPHAN_REAP_MIN_AGE, default 900 s, is the age an orphan tree must
# reach first). A suite must never sweep the host it runs on: run-tests.sh exports ORPHAN_REAP_TEST_DISABLE=1 and no host config can win.
ORPHAN_REAP_ENABLED=${ORPHAN_REAP_ENABLED:-1}
[ "${ORPHAN_REAP_TEST_DISABLE:-0}" != "1" ] || ORPHAN_REAP_ENABLED=0

# Direct-route repos (#632): the pipeline never runs them — launcher.sh refuses the launch (exit 2, no --force), the goal
# machinery ignores their tickets, the supervisor's repo lists drop them (direct_route_drop below), and for run state left on
# disk from before the switch the supervisor's step-1 restart loop and held loop skip the run and its do_launch refuses it
# (#882). Set AFTER the host override so no config.local.sh can clear it.
# Changed only by an interactive session with subagents — never launcher.sh, agent-go, a goal or the supervisor (#632).
DIRECT_ROUTE_REPOS=("jpmoya/claude-agents" "Benjis-Plants/benjis-field-services")
# direct_route_repo <owner/repo[:path]> -> 0 when the repo is in DIRECT_ROUTE_REPOS, 1 otherwise. Case-insensitive (GitHub
# owner/repo is); only the part before the first ":" is compared, so a DISPATCH_REPOS-shaped "owner/repo:/path" entry works.
direct_route_repo() {
  local want=$1 e
  want=$(printf '%s' "${want%%:*}" | tr '[:upper:]' '[:lower:]')
  [ -n "$want" ] || return 1
  for e in ${DIRECT_ROUTE_REPOS[@]+"${DIRECT_ROUTE_REPOS[@]}"}; do
    [ "$(printf '%s' "${e%%:*}" | tr '[:upper:]' '[:lower:]')" = "$want" ] && return 0
  done
  return 1
}
# direct_route_drop <array name> — rebuilds that repo list in the current shell without its direct-route entries. Each drop is
# appended to DIRECT_ROUTE_DROPPED as "<array name> <owner/repo>" (one per line) so the supervisor can log it: a re-added
# config.local.sh entry is harmless, every consumer of the lists (dispatch, intake, spec, sweep, reconcile, scan, goals) sees
# the filtered arrays.
DIRECT_ROUTE_DROPPED=""
direct_route_drop() {
  local _n=$1 _e; local -a _kept=()
  eval "set -- \${$_n[@]+\"\${$_n[@]}\"}"
  for _e in "$@"; do
    if direct_route_repo "$_e"; then DIRECT_ROUTE_DROPPED="$DIRECT_ROUTE_DROPPED$_n ${_e%%:*}"$'\n'; else _kept+=("$_e"); fi
  done
  eval "$_n=(\${_kept[@]+\"\${_kept[@]}\"})"
}
for _n in DISPATCH_REPOS SCAN_ONLY_REPOS; do direct_route_drop "$_n"; done; unset _n

# #332: one-time move of the old /tmp run state to the durable path (only when the new path is absent), leaving a symlink so
# processes started before the move, and agent docs that still name /tmp/pipeline, keep writing to the same place.
# PIPE_LEGACY is pinned away from the real /tmp/pipeline by tests/run-tests.sh (#341).
if [ "$PIPE_DEFAULTED" = 1 ] && [ "$PIPE" = "$HOME/.claude/pipeline/state" ]; then
  PIPE_LEGACY="${PIPE_LEGACY:-/tmp/pipeline}"
  if [ ! -e "$PIPE" ] && [ -d "$PIPE_LEGACY" ] && [ ! -L "$PIPE_LEGACY" ]; then
    mkdir -p "$(dirname "$PIPE")" && mv "$PIPE_LEGACY" "$PIPE" && ln -s "$PIPE" "$PIPE_LEGACY"
  fi
fi
# #332: pids stored before the last reboot may now belong to unrelated processes, so the supervisor's `kill -0` alive test
# could call a dead run alive forever. On the first config.sh load after a boot, overwrite every stored pid with one that
# cannot exist; the existing dead-process restart path then relaunches the run (state itself survived).
if [ -d "$PIPE" ]; then
  _boot="${PIPELINE_BOOT_EPOCH:-}"
  if [ -z "$_boot" ]; then
    if [ -r /proc/stat ]; then _boot=$(awk '/^btime/ {print $2}' /proc/stat) || _boot=
    else _boot=$( { /usr/sbin/sysctl -n kern.boottime || sysctl -n kern.boottime; } 2>/dev/null | sed -n 's/.*{ sec = \([0-9]*\).*/\1/p') || _boot=; fi
  fi
  case "$_boot" in ''|*[!0-9]*) ;; *)
    _prev=$(cat "$PIPE/.boot-epoch" 2>/dev/null) || _prev=
    if [ "$_prev" != "$_boot" ]; then
      # no stamp yet = first deploy of this change: live runs are still alive, only record the boot
      if [ -n "$_prev" ]; then for _pf in "$PIPE"/*.pid; do [ -f "$_pf" ] && echo 2147483646 > "$_pf"; done; fi
      echo "$_boot" > "$PIPE/.boot-epoch"
    fi ;;
  esac
  unset _boot _pf _prev
fi

# Prepend the tool dirs, but keep any that the caller already put on PATH where it put them: tests (and
# operators) shadow claude/gh with stubs by putting a dir first, and an unconditional prepend let the real
# /usr/local/bin/claude or /opt/homebrew/bin/claude win over the stub on a Mac (68 test failures on main).
_pp=""
for _d in "$HOME/.local/bin" "$HOME/bin" /usr/local/bin /opt/homebrew/bin; do
  case ":$PATH:" in *":$_d:"*) ;; *) _pp="$_pp$_d:" ;; esac
done
export PATH="$_pp$PATH"; unset _pp _d
# Node pin (docs/host-sync.md): headless agents run the pinned major on every host (CI uses 22). Homebrew's keg-only node@22
# is preferred when present; the VM's system node is already 22. bin/host-drift.py alerts if the pipeline PATH resolves another major.
PIPELINE_NODE_MAJOR="${PIPELINE_NODE_MAJOR:-22}"
for _nd in "/opt/homebrew/opt/node@$PIPELINE_NODE_MAJOR/bin" "/usr/local/opt/node@$PIPELINE_NODE_MAJOR/bin"; do
  [ -x "$_nd/node" ] && { export PATH="$_nd:$PATH"; break; }
done
unset _nd

# GitHub API budget guard (gh-budget.sh): call log, quota tiers, short read cache. Thresholds are REST/GraphQL "remaining" calls.
GH_QUOTA_OPTIONAL_BELOW="${GH_QUOTA_OPTIONAL_BELOW:-1500}"   # below this, optional work (status push, stale digest, scan-backlog, held-goal evaluation, worktree sweep, status reconcile) is skipped
GH_QUOTA_ESSENTIAL_BELOW="${GH_QUOTA_ESSENTIAL_BELOW:-300}"  # below this, only essential work (restarting live runs, draining already-queued launches) runs; 0 = no gh call until the reset
GH_QUOTA_TTL_SECS="${GH_QUOTA_TTL_SECS:-60}"                 # `gh api rate_limit` is read at most this often (cached in $PIPE/gh-quota)
GH_CACHE_TTL_SECS="${GH_CACHE_TTL_SECS:-60}"                 # milestone/label/registry reads are reused this long (0 = off); a single issue/its comments has no TTL, see #637; all flushed by any write
if [ -f "$(dirname "${BASH_SOURCE[0]}")/gh-budget.sh" ]; then . "$(dirname "${BASH_SOURCE[0]}")/gh-budget.sh"
else   # config.sh copied without its siblings (a test fixture): the budget guard is simply absent
  GH_BUDGET_ENABLED=0; gh_class() { :; }; gh_tier_allows() { return 0; }; gh_tick_due() { return 0; }; gh_cache_clear() { :; }; gh_since_sync() { return 0; }
fi

# GitHub webhook events (#773, webhook-events.sh / webhook-receiver.py). Kill switch, default OFF: 0 = the supervisor polls exactly as
# before, the receiver launcher refuses to start and no status banner is published; 1 = the supervisor reads the local event queue and
# does the full since-sync per repo only every WEBHOOK_FALLBACK_POLL_MINUTES (the fallback poll that heals dropped deliveries).
# The secrets (WEBHOOK_SECRET, WEBHOOK_PULL_TOKEN) and, on the Mac, WEBHOOK_RECEIVER_URL live in config.local.sh only (see config.local.example.sh).
WEBHOOK_EVENTS_ENABLED="${WEBHOOK_EVENTS_ENABLED:-0}"
WEBHOOK_FALLBACK_POLL_MINUTES="${WEBHOOK_FALLBACK_POLL_MINUTES:-20}"   # full since-sync per repo at most this often while enabled
WEBHOOK_OWNERS="${WEBHOOK_OWNERS:-Benjis-Plants jpmoya/claude-agents}"   # owners (or owner/repo, for a user account) that have a webhook; any other repo keeps the plain since-sync
WEBHOOK_STALE_MINUTES="${WEBHOOK_STALE_MINUTES:-30}"                  # status banner "no webhook received in N minutes" past this age
WEBHOOK_TRUST_SECS="${WEBHOOK_TRUST_SECS:-600}"                        # other processes trust the event-applied cache while the supervisor's last apply is this fresh
if [ -f "$(dirname "${BASH_SOURCE[0]}")/webhook-events.sh" ]; then . "$(dirname "${BASH_SOURCE[0]}")/webhook-events.sh"
else webhook_tick_prepare() { :; }; webhook_last_event_at_json() { :; }; WEBHOOK_EVENTS_ENABLED=0   # copied without its siblings (a test fixture): polling only
fi
