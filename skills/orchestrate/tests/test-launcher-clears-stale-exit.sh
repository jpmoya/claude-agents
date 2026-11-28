# Regression for claude-agents#753 — the restart path times a run up to its .exit mtime, so a .exit left
# by an earlier run must not outlive a manual launch: if that manual run is killed it writes none, and the
# stale file would clamp the run to 0 s and call it transient. launcher.sh removes it before the launch.
#
# Reuses the sq_* helpers of test-supervisor-queued-not-counted.sh (sourced here with run_test neutralised,
# as test-supervisor-exit-mtime-duration.sh does).

HERE_LX=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if ! declare -f sq_env >/dev/null 2>&1; then
  eval "lx_real_$(declare -f run_test)"
  run_test() { :; }
  . "$HERE_LX/test-supervisor-queued-not-counted.sh"
  eval "$(declare -f lx_real_run_test | sed '1s/lx_real_run_test/run_test/')"
fi

test_lx_killed_manual_run_is_not_timed_from_an_earlier_runs_exit() {
  sq_env open
  echo 'MEM_FLOOR_MB=0' > "$SQ_HOME/.claude/pipeline/config.local.sh"
  printf '#!/bin/bash\n: > "$(dirname "$0")/started"\nexec /bin/sleep 30\n' > "$SQ_GH/claude"
  chmod +x "$SQ_GH/claude"
  sq_marker "$SQ_READY"
  mk_restarting "$SQ_PIPE" 42 "$SQ_REPO"   # an earlier run, so its .exit sits under the run key the launcher uses
  local exf; exf="$(rkp "$SQ_PIPE/orch-42.exit")"
  echo 0 > "$exf"
  python3 -c "import os,sys,time; t=time.time()-3600; os.utime(sys.argv[1], (t, t))" "$exf"

  local out rc pid kids i=0
  out=$(sq_run "$ORCH_SQ" "$SQ_REPO" 42 2>&1); rc=$?
  while [ ! -e "$SQ_GH/started" ] && [ $i -lt 80 ]; do sleep 0.1; i=$((i + 1)); done
  pid=$(cat "$(rkp "$SQ_PIPE/orch-42.pid")" 2>/dev/null)
  if [ ! -e "$SQ_GH/started" ] || [ -z "$pid" ]; then sq_cleanup; fail "#753/stale: manual launch did not start (rc=$rc): $out"; return 1; fi

  # Kill the run: the wrapper first, so it never gets to write .exit, then the stub it was waiting on.
  kids=$(pgrep -P "$pid")
  kill -KILL "$pid" $kids 2>/dev/null
  i=0; while kill -0 "$pid" 2>/dev/null && [ $i -lt 80 ]; do sleep 0.1; i=$((i + 1)); done
  local after_kill; after_kill=$(sq_present "$exf")

  # The killed run lasted 600 s (> MIN_RUN_SECS=180); the old .exit predates its launch.
  sq_iso_ago 600 > "$(rkp "$SQ_PIPE/orch-42.launched-at")"
  printf '#!/bin/bash\nexit 0\n' > "$SQ_GH/claude"
  sq_tick
  local secs transient count
  secs=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['history'][-1]['run_secs'])" "$(rkp "$SQ_PIPE/orch-42.restarts")" 2>/dev/null || echo "NO-HISTORY")
  transient=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['history'][-1]['transient'])" "$(rkp "$SQ_PIPE/orch-42.restarts")" 2>/dev/null || echo "NO-HISTORY")
  count=$(sq_restarts_field count)
  sq_cleanup
  assert_eq "$after_kill" "absent" "#753/stale: manual launch removed the earlier run's .exit" || return 1
  assert_eq "$transient" "False" "#753/stale: killed 600s run is not transient" || return 1
  assert_eq "$count" "1" "#753/stale: counted as no-progress" || return 1
  # 600 s plus the time the tick takes to reach the run
  case "$secs" in ''|*[!0-9]*) fail "#753/stale: numeric run_secs expected, got [$secs]"; return 1 ;; esac
  [ "$secs" -ge 600 ] && [ "$secs" -lt 660 ] || { fail "#753/stale: run_secs should be about 600, got $secs"; return 1; }
}

run_test test_lx_killed_manual_run_is_not_timed_from_an_earlier_runs_exit
