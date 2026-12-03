# #897: hooks/proc-reap.py ends the process trees an agent left behind; stage-run.sh calls it at stage end, the supervisor
# sweeps with it, limit-shells.sh guards one test run per pipeline session with it, and limit-shells.sh no longer kills tool
# shells by age. Decision cases run on fixture process tables (--table, --dry-run: nothing is signalled). Real-process cases
# start their own processes under a made-up session id that nothing else on the host can carry, and only ever look for that id.
# Expected values come from the ticket and the fixtures below, never from the script. Prefix rp_ / RP_. Bash 3.2 compatible.

HERE_PR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_PR=$(cd "$HERE_PR/../../.." && pwd)
REAP_PR="$ROOT_PR/hooks/proc-reap.py"
LIMIT_PR="$ROOT_PR/hooks/limit-shells.sh"
WRAP_PR="$ROOT_PR/skills/orchestrate/stage-run.sh"
RP_UID=$(id -u)

rp_fake_sid() { python3 -c 'import uuid; print("00000000-0897-4000-8000-" + uuid.uuid4().hex[:12])'; }

# rp_sleeper <name> <session id> [parent-script-name] — starts a node (or python3) process that sleeps 120 s, reparented to
# PID 1 like a tool-call orphan, with CLAUDE_CODE_SESSION_ID=<id> and PIPELINE_AGENT set. Its argv is "<interp> <dir>/<name> run"
# (name it vitest to look like a test runner). With a parent-script-name, it is started under a bash script of that name instead
# (still detached from this shell), e.g. "claude" to look attached to a claude CLI. Echoes the sleeper's pid.
rp_sleeper() {
  local name=$1 sid=$2 parent=${3:-} d interp
  d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  if command -v node >/dev/null 2>&1; then
    interp=node; printf 'setTimeout(function(){}, 120000);\n' > "$d/$name"
  else
    interp=python3; printf 'import time\ntime.sleep(120)\n' > "$d/$name"
  fi
  if [ -n "$parent" ]; then
    printf '#!/bin/bash\n%s "%s/%s" run & echo $! > "%s/pid"\nwait\n' "$interp" "$d" "$name" "$d" > "$d/$parent"
    chmod +x "$d/$parent"
    ( CLAUDE_CODE_SESSION_ID=$sid PIPELINE_AGENT=fullstack-developer "$d/$parent" </dev/null >/dev/null 2>&1 & )
  else
    ( CLAUDE_CODE_SESSION_ID=$sid PIPELINE_AGENT=fullstack-developer "$interp" "$d/$name" run </dev/null >/dev/null 2>&1 &
      echo $! > "$d/pid" )
  fi
  local n=0; while [ ! -s "$d/pid" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  sleep 0.3
  cat "$d/pid"
}
rp_alive() { kill -0 "$1" 2>/dev/null; }
rp_gone_within() {  # <pid> <tenths>
  local n=0; while rp_alive "$1" && [ $n -lt "$2" ]; do sleep 0.1; n=$((n + 1)); done
  ! rp_alive "$1"
}
rp_cleanup() { local p; for p in "$@"; do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; return 0; }

# ---- fixtures --------------------------------------------------------------------------------------------------------
rp_row() {  # rp_row <pid> <ppid> <age> <args> [env-json|null] [uid] [cwd_deleted true|false]
  jq -nc --argjson pid "$1" --argjson ppid "$2" --argjson age "$3" --arg args "$4" --argjson env "${5:-null}" \
    --argjson uid "${6:-$RP_UID}" --argjson cd "${7:-false}" '{pid:$pid, ppid:$ppid, age:$age, args:$args, env:$env, uid:$uid, cwd_deleted:$cd}'
}
rp_env() { jq -nc --arg s "$1" --arg a "${2:-}" '{CLAUDE_CODE_SESSION_ID:$s} + (if $a == "" then {} else {PIPELINE_AGENT:$a} end)'; }
rp_table() { jq -s . > "$1"; }

RP_STAGE_ARGS='/bin/bash /h/.claude/skills/orchestrate/stage-run.sh --lane fast -- claude --dangerously-skip-permissions --agent fullstack-developer -p Fix'
RP_TOOL_SHELL="/bin/bash -c source /h/.claude/shell-snapshots/snapshot-bash-1.sh 2>/dev/null || true && eval 'npm test | tail -20'"
RP_WORKER='/usr/bin/node --require /x/node_modules/vitest/suppress-warnings.cjs /x/node_modules/vitest/dist/workers/forks.js'

rp_sweep_table() {  # <file> <pid-dir>. Live sessions: S2 (claude 1301 runs it). S1 and S3 are over.
  {
    rp_row 1 0 99999 '/sbin/init'
    rp_row 500 1 99999 '/usr/lib/systemd/systemd --user'
    # A: old orphaned pipeline test run (npm -> sh -> vitest -> worker): ended as one tree
    rp_row 1000 1 2000 'npm test' "$(rp_env S1 fullstack-developer)"
    rp_row 1001 1000 2000 'sh -c vitest run'
    rp_row 1002 1001 2000 'node /x/node_modules/.bin/vitest run' "$(rp_env S1 fullstack-developer)"
    rp_row 1003 1002 1990 "$RP_WORKER" "$(rp_env S1 fullstack-developer)"
    # B: an ended session's run, but younger than --dead-min-age (120 s): kept this tick
    rp_row 1100 1 100 'npm test' "$(rp_env S1 fullstack-developer)"
    # C: an interactive session's orphan (no PIPELINE_AGENT)
    rp_row 1200 1 5000 'npm test' "$(rp_env S9)"
    # D: a live stage: stage-run.sh under PID 1 -> claude -> tool shell -> npm test
    rp_row 1300 1 5000 "$RP_STAGE_ARGS" "$(rp_env ORCH fullstack-developer)"
    rp_row 1301 1300 5000 'claude --session-id S2 --dangerously-skip-permissions --agent fullstack-developer -p Fix' "$(rp_env ORCH fullstack-developer)"
    rp_row 1302 1301 1000 "$RP_TOOL_SHELL" "$(rp_env S2 fullstack-developer)"
    rp_row 1303 1302 1000 'npm test' "$(rp_env S2 fullstack-developer)"
    # E: listed in a pid file
    rp_row 1400 1 5000 'npm run build' "$(rp_env S1 fullstack-developer)"
    # F: a CI runner job environment
    rp_row 1500 1 5000 'npm test' "$(jq -nc '{CLAUDE_CODE_SESSION_ID:"S1", PIPELINE_AGENT:"x", GITHUB_ACTIONS:"true"}')"
    # G: another user
    rp_row 1600 1 5000 'npm test' "$(rp_env S1 fullstack-developer)" 4242
    # H: an ended session's dev server: ended (any kind of process once the session is over)
    rp_row 1700 1 20000 'next-server (v16.5.0)' "$(rp_env S1 fullstack-developer)"
    # H2: a live session's dev server orphan: not a runner, session still running -> reported, kept
    rp_row 1710 1 20000 'next-server (v16.5.0)' "$(rp_env S2 fullstack-developer)"
    # J: an orphan reparented to the user's systemd
    rp_row 1800 500 3000 'node /x/node_modules/.bin/vitest run' "$(rp_env S3 test-writer)"
    # K: the orchestrator's launch wrapper under PID 1
    rp_row 1900 1 9000 "bash -c echo 300 > /proc/self/oom_score_adj; claude --agent orchestrator -p \"\$1\"" "$(rp_env ORCH2 fullstack-developer)"
    # L: a live session's orphaned run, 300 s old, whose worktree was removed: ended
    rp_row 1950 1 300 'npm test' "$(rp_env S2 fullstack-developer)" "$RP_UID" true
    # M: a live session's orphaned run, 300 s old, worktree still there: younger than --min-age -> reported, kept
    rp_row 1960 1 300 'npm test' "$(rp_env S2 fullstack-developer)"
    # N: a live session's orphaned run older than --min-age: ended
    rp_row 1970 1 1000 'npx vitest run' "$(rp_env S2 fullstack-developer)"
  } | rp_table "$1"
  echo 1400 > "$2/orch-x.pid"
}

test_rp_sweep_ends_only_abandoned_pipeline_orphans() {
  local d out; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  rp_sweep_table "$d/t.json" "$d"
  out=$(python3 "$REAP_PR" --sweep --min-age 900 --pid-dir "$d" --table "$d/t.json" --report "$d/left" --dry-run)
  assert_contains "$out" "END pid=1000 age=2000s procs=4" "old pipeline orphan ended with its whole tree (npm, sh, vitest, worker)" || return 1
  assert_contains "$out" "END pid=1700 " "an ended session's dev server is ended" || return 1
  assert_contains "$out" "END pid=1800 " "orphan under the user's systemd ended" || return 1
  assert_contains "$out" "END pid=1950 " "runner in a deleted worktree ended before --min-age" || return 1
  assert_contains "$out" "END pid=1970 " "a live session's runner orphan past --min-age ended" || return 1
  assert_eq "$(printf '%s\n' "$out" | grep -c '^END')" 5 "nothing else is ended (B C D E F G H2 K M kept)" || return 1
  assert_contains "$(cat "$d/left")" "pid=1710 " "live session's non-runner orphan is reported" || return 1
  assert_contains "$(cat "$d/left")" "pid=1960 " "young runner orphan of a live session is reported" || return 1
  assert_not_contains "$(cat "$d/left")" "pid=1200 " "an interactive orphan is not even reported" || return 1
  out=$(python3 "$REAP_PR" --sweep --min-age 900 --restrict-session S3 --table "$d/t.json" --dry-run)
  assert_eq "$(printf '%s\n' "$out" | grep -c '^END')" 1 "--restrict-session limits the sweep to one session" || return 1
  rm -rf "$d"
}

test_rp_session_ends_every_tree_of_that_session_only() {
  local d out; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  {
    rp_row 1 0 99999 '/sbin/init'
    rp_row 2000 1 10 'npm test' "$(rp_env S1 code-reviewer)"
    rp_row 2001 2000 10 'sh -c vitest run'                       # unreadable env (macOS platform binary): still in the tree
    rp_row 2002 2001 10 'node /x/node_modules/.bin/vitest run' "$(rp_env S1 code-reviewer)"
    rp_row 2100 1 4000 'next-server (v16.5.0)' "$(rp_env S1 code-reviewer)"
    rp_row 2200 1 4000 'npm test' "$(rp_env S-OTHER code-reviewer)"
    rp_row 2300 1 30 '/bin/bash /h/.claude/skills/orchestrate/report-status.sh tick' "$(rp_env S1 code-reviewer)"
    rp_row 2400 1 30 'claude --agent product-manager -p hi' "$(rp_env S1 code-reviewer)"
  } | rp_table "$d/t.json"
  out=$(python3 "$REAP_PR" --session S1 --table "$d/t.json" --dry-run)
  assert_contains "$out" "END pid=2000 age=10s procs=3" "orphaned run ended as one tree, no separate vitest root" || return 1
  assert_contains "$out" "END pid=2100 " "the stage's dev server ended" || return 1
  assert_eq "$(printf '%s\n' "$out" | grep -c '^END')" 2 "other session, pipeline tooling and claude processes are kept" || return 1
  out=$(python3 "$REAP_PR" --session "" --table "$d/t.json" --dry-run)
  assert_eq "$out" "" "an empty session id ends nothing" || return 1
  rm -rf "$d"
}

rp_guard_table() {  # <file> <with-attached 0|1>
  {
    rp_row 1 0 99999 '/sbin/init'
    rp_row 3000 1 900 'claude --session-id S1 --dangerously-skip-permissions --agent fullstack-developer -p Fix' "$(rp_env ORCH fullstack-developer)"
    if [ "$2" = 1 ]; then
      rp_row 3001 3000 300 "$RP_TOOL_SHELL" "$(rp_env S1 fullstack-developer)"
      rp_row 3002 3001 300 'npm test' "$(rp_env S1 fullstack-developer)"
    fi
    rp_row 3100 1 600 'npm test' "$(rp_env S1 fullstack-developer)"
    rp_row 3101 3100 600 'node /x/node_modules/.bin/vitest run' "$(rp_env S1 fullstack-developer)"
    rp_row 3200 1 600 'npm test' "$(rp_env S2 fullstack-developer)"
  } | rp_table "$1"
}
rp_guard() {  # <table> <command> [PIPELINE_AGENT] — sets RP_RC, RP_OUT, RP_ERR
  local d; d=$(dirname "$1")
  jq -nc --arg c "$2" '{session_id:"S1", tool_name:"Bash", tool_input:{command:$c}}' \
    | env PIPELINE_AGENT="${3-fullstack-developer}" python3 "$REAP_PR" --guard --table "$1" --dry-run > "$d/o" 2> "$d/e"
  RP_RC=$?; RP_OUT=$(cat "$d/o"); RP_ERR=$(cat "$d/e")
}

test_rp_guard_ends_abandoned_run_and_blocks_while_one_is_attached() {
  local d; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  rp_guard_table "$d/a.json" 1
  rp_guard "$d/a.json" "npm test 2>&1 | tail -20"
  assert_eq "$RP_RC" 2 "second run refused while the first is attached" || return 1
  assert_contains "$RP_ERR" "BLOCKED: this session already has a test run in progress (pid 3002" "message names the attached run" || return 1
  assert_contains "$RP_OUT" "END pid=3100 " "the session's abandoned run is ended" || return 1
  assert_not_contains "$RP_OUT" "pid=3200" "another session's run is not touched" || return 1
  rp_guard_table "$d/b.json" 0
  rp_guard "$d/b.json" "npx vitest run src/a.test.ts"
  assert_eq "$RP_RC" 0 "allowed once nothing is attached" || return 1
  assert_contains "$RP_OUT" "END pid=3100 " "abandoned run ended before the new one starts" || return 1
  rp_guard "$d/a.json" "npm test" ""
  assert_eq "$RP_RC:$RP_OUT" "0:" "interactive session (no PIPELINE_AGENT): guard does nothing" || return 1
  rm -rf "$d"
}

test_rp_guard_only_reacts_to_test_commands() {
  local d c; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  rp_guard_table "$d/a.json" 1
  for c in "npm test" "cd /x && npx vitest run src/a.test.ts" "npm run test:unit 2>&1 | tail -20" "pnpm exec vitest" \
           "timeout 600 npx playwright test" "python3 -m pytest -q" "CI=1 yarn test" "node_modules/.bin/vitest run" "npm t"; do
    rp_guard "$d/a.json" "$c"
    assert_eq "$RP_RC" 2 "test command recognised: $c" || return 1
  done
  for c in "git commit -m 'fix vitest config'" "grep -rn vitest package.json" "npm run build" "ls tests" "cat test-results.txt" \
           "gh pr view 12 --json title"; do
    rp_guard "$d/a.json" "$c"
    assert_eq "$RP_RC:$RP_OUT" "0:" "not a test command: $c" || return 1
  done
  rm -rf "$d"
}

# ---- real processes ----------------------------------------------------------------------------------------------------
test_rp_session_mode_kills_real_orphan_tree_and_spares_others() {
  local sid other p q
  sid=$(rp_fake_sid); other=$(rp_fake_sid)
  p=$(rp_sleeper vitest "$sid"); q=$(rp_sleeper vitest "$other")
  rp_alive "$p" && rp_alive "$q" || { rp_cleanup "$p" "$q"; fail "sleepers did not start"; return 1; }
  python3 "$REAP_PR" --session "$sid" --grace 1 >/dev/null
  rp_gone_within "$p" 30 || { rp_cleanup "$p" "$q"; fail "orphan of the ended session still alive"; return 1; }
  rp_alive "$q" || { fail "another session's process was killed"; return 1; }
  rp_cleanup "$q"
}

test_rp_stage_run_reaps_stage_leftovers_and_bounds_bg_wait() {
  local d out orphan
  d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX"); mkdir -p "$d/bin" "$d/home/logs/pipeline" "$d/pipe"
  # stub claude: like the real CLI, exports the session id it was given to what it starts, leaves an orphan behind, exits 0
  cat > "$d/bin/claude" <<EOF
#!/bin/bash
printf '%s' "\${CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS:-unset}" > "$d/ceiling"
export CLAUDE_CODE_SESSION_ID=\$2
printf 'setTimeout(function(){}, 120000);\n' > "$d/vitest"
if command -v node >/dev/null 2>&1; then ( node "$d/vitest" run </dev/null >/dev/null 2>&1 & echo \$! > "$d/orphan" )
else ( python3 -c 'import time; time.sleep(120)' </dev/null >/dev/null 2>&1 & echo \$! > "$d/orphan" ); fi
exit 0
EOF
  chmod +x "$d/bin/claude"
  ( cd "$d/home" && env PATH="$d/bin:$PATH" HOME="$d/home" PIPE="$d/pipe" LOGDIR="$d/home/logs/pipeline" \
      CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 PIPELINE_AGENT=code-reviewer \
      "$WRAP_PR" -- claude --agent code-reviewer -p "Review." >/dev/null 2>&1 )
  orphan=$(cat "$d/orphan" 2>/dev/null)
  [ -n "$orphan" ] || { fail "stub left no orphan"; return 1; }
  rp_gone_within "$orphan" 30 || { rp_cleanup "$orphan"; fail "stage-run left the stage's orphan running"; return 1; }
  assert_eq "$(cat "$d/ceiling")" 1800000 "stage gets a 30 min background-wait ceiling, not the orchestrator's 0" || return 1
  ( cd "$d/home" && env PATH="$d/bin:$PATH" HOME="$d/home" PIPE="$d/pipe" LOGDIR="$d/home/logs/pipeline" \
      STAGE_BG_WAIT_CEILING_MS=5000 "$WRAP_PR" -- claude --agent code-reviewer -p "Review." >/dev/null 2>&1 )
  assert_eq "$(cat "$d/ceiling")" 5000 "STAGE_BG_WAIT_CEILING_MS overrides the ceiling" || return 1
  rp_cleanup "$(cat "$d/orphan" 2>/dev/null)"
  rm -rf "$d"
}

rp_hook() {  # <session id> <command> [extra env...] — runs limit-shells.sh as Claude Code would; sets RP_RC, RP_ERR
  local d; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX")
  local sid=$1 cmd=$2; shift 2
  jq -nc --arg s "$sid" --arg c "$cmd" '{session_id:$s, tool_name:"Bash", tool_input:{command:$c}}' \
    | env LIMIT_SHELLS_LOG="$d/log" PROC_REAP_LOG="$d/reap.log" LIMIT_SHELLS_MAX_PER_SESSION=999 LIMIT_SHELLS_MAX_GLOBAL=999 \
        LIMIT_SHELLS_MAX_TOTAL=999 "$@" bash "$LIMIT_PR" 2> "$d/e"
  RP_RC=$?; RP_ERR=$(cat "$d/e"); rm -rf "$d"
}

test_rp_limit_shells_guard_wiring_real_processes() {
  local sid p a
  sid=$(rp_fake_sid)
  p=$(rp_sleeper vitest "$sid")                 # abandoned run of this session (parent is PID 1)
  rp_hook "$sid" "npm test" PIPELINE_AGENT=fullstack-developer
  assert_eq "$RP_RC" 0 "no attached run: command allowed" || { rp_cleanup "$p"; return 1; }
  rp_gone_within "$p" 50 || { rp_cleanup "$p"; fail "abandoned run of the session not ended by the guard"; return 1; }
  a=$(rp_sleeper vitest "$sid" claude)          # a run still attached to a "claude" parent
  rp_hook "$sid" "npm test" PIPELINE_AGENT=fullstack-developer
  assert_eq "$RP_RC" 2 "attached run: second test command refused" || { rp_cleanup "$a"; return 1; }
  assert_contains "$RP_ERR" "BLOCKED: this session already has a test run in progress (pid $a" "names the attached run" || { rp_cleanup "$a"; return 1; }
  rp_alive "$a" || { fail "the attached run was killed"; return 1; }
  rp_hook "$sid" "npm test"
  assert_eq "$RP_RC" 0 "without PIPELINE_AGENT (interactive) the guard is off" || { rp_cleanup "$a"; return 1; }
  rp_alive "$a" || { fail "interactive call touched the run"; return 1; }
  rp_cleanup "$a"
}

test_rp_limit_shells_no_longer_kills_by_age() {
  # The removed loop read `ps -eo pid,etimes,command` and SIGTERMed every "claude.*bash" line older than 600 s. Serve it a
  # 9999 s old tool-shell row naming a real process of ours: it must survive.
  local d p; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX"); mkdir -p "$d/bin"
  ( sleep 60 </dev/null >/dev/null 2>&1 & echo $! > "$d/pid" ); p=$(cat "$d/pid")
  cat > "$d/bin/ps" <<EOF
#!/bin/bash
case "\$*" in *etimes*) printf '%s 9999 /bin/bash -c source /h/.claude/shell-snapshots/snapshot-bash-1.sh && eval sleep\n' "$p" ;; esac
exit 0
EOF
  chmod +x "$d/bin/ps"
  printf '{}' | env PATH="$d/bin:$PATH" LIMIT_SHELLS_LOG="$d/log" bash "$LIMIT_PR" >/dev/null 2>&1
  sleep 0.3
  rp_alive "$p" || { fail "limit-shells.sh killed a tool shell by age"; return 1; }
  kill "$p" 2>/dev/null; rm -rf "$d"
}

# rp_hang_stub <dir> — stub claude that exports its --session-id like the real CLI, records it, leaves a pipeline orphan (a fake
# vitest under PID 1) and then hangs until signalled. Files: <dir>/sid, <dir>/orphan, <dir>/stub.pid.
rp_hang_stub() {
  mkdir -p "$1/bin"
  cat > "$1/bin/claude" <<STUB
#!/bin/bash
echo \$\$ > "$1/stub.pid"; printf '%s' "\$2" > "$1/sid"
export CLAUDE_CODE_SESSION_ID=\$2
printf 'setTimeout(function(){}, 120000);\n' > "$1/vitest"
if command -v node >/dev/null 2>&1; then ( node "$1/vitest" run </dev/null >/dev/null 2>&1 & echo \$! > "$1/orphan" )
else ( python3 -c 'import time; time.sleep(120)' </dev/null >/dev/null 2>&1 & echo \$! > "$1/orphan" ); fi
trap 'exit 143' TERM
sleep 120 & wait
STUB
  chmod +x "$1/bin/claude"
}
rp_wait_file() { local n=0; while [ ! -s "$1" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n + 1)); done; [ -s "$1" ]; }

test_rp_stage_run_term_still_reaps() {
  local d w orphan
  d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX"); mkdir -p "$d/home/logs/pipeline" "$d/pipe"; rp_hang_stub "$d"
  ( cd "$d/home" && exec env PATH="$d/bin:$PATH" HOME="$d/home" PIPE="$d/pipe" LOGDIR="$d/home/logs/pipeline" PIPELINE_AGENT=code-reviewer \
      "$WRAP_PR" -- claude --agent code-reviewer -p "Review." >/dev/null 2>&1 ) & w=$!
  rp_wait_file "$d/orphan" || { kill "$w" 2>/dev/null; fail "stub never started"; return 1; }
  orphan=$(cat "$d/orphan"); sleep 0.3
  kill -TERM "$w"; wait "$w" 2>/dev/null
  rp_gone_within "$orphan" 30 || { rp_cleanup "$orphan" "$(cat "$d/stub.pid")"; fail "orphan survived a TERMed stage"; return 1; }
  rp_cleanup "$(cat "$d/stub.pid" 2>/dev/null)"; rm -rf "$d"
}

test_rp_sweep_reaps_after_stage_run_sigkill() {
  local d w orphan sid
  d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX"); mkdir -p "$d/home/logs/pipeline" "$d/pipe"; rp_hang_stub "$d"
  ( cd "$d/home" && exec env PATH="$d/bin:$PATH" HOME="$d/home" PIPE="$d/pipe" LOGDIR="$d/home/logs/pipeline" PIPELINE_AGENT=code-reviewer \
      "$WRAP_PR" -- claude --agent code-reviewer -p "Review." >/dev/null 2>&1 ) & w=$!
  rp_wait_file "$d/orphan" || { kill "$w" 2>/dev/null; fail "stub never started"; return 1; }
  orphan=$(cat "$d/orphan"); sid=$(cat "$d/sid")
  kill -KILL "$w"; kill -KILL "$(cat "$d/stub.pid")"; wait "$w" 2>/dev/null; sleep 0.3   # the whole stage dies hard, no cleanup ran
  rp_alive "$orphan" || { fail "fixture: orphan should still be running after SIGKILL"; return 1; }
  # one sweep, restricted to this test's own session id so nothing else on the host is considered; ages zeroed for the test
  python3 "$REAP_PR" --sweep --restrict-session "$sid" --dead-min-age 0 --min-age 99999 --grace 1 >/dev/null
  rp_gone_within "$orphan" 30 || { rp_cleanup "$orphan"; fail "sweep left the dead stage's orphan running"; return 1; }
  rm -rf "$d"
}

rp_obs_run() {  # <fake proc-reap exit code> <its stdout> — runs orphan_sweep with fake curl, Sentry DSN and Slack URL; sets RP_CURL
  local d; d=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-reap.XXXXXX"); mkdir -p "$d/bin" "$d/log" "$d/pipe"
  printf 'import sys\nsys.stdout.write(%s)\nsys.exit(%s)\n' "$(jq -n --arg o "$2" '$o')" "$1" > "$d/fake-reap.py"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/curl.log"\nexit 0\n' "$d" > "$d/bin/curl"; chmod +x "$d/bin/curl"
  ( PATH="$d/bin:$PATH"; PIPE="$d/pipe"; LOGDIR="$d/log"; HOME="$d"
    SENTRY_DSN="https://k3y@sentry.example.invalid/42"; SLACK_WEBHOOK_URL="https://hooks.example.invalid/T/B/x"
    . "$ROOT_PR/skills/orchestrate/pipeline-lib.sh"; PROC_REAP_PY="$d/fake-reap.py" orphan_sweep )
  RP_CURL=$(cat "$d/curl.log" 2>/dev/null); rm -rf "$d"
}

test_rp_sweep_failure_is_captured_and_kills_are_announced() {
  rp_obs_run 3 ""
  assert_contains "$RP_CURL" "https://sentry.example.invalid/api/42/store/" "a failed sweep is sent to Sentry" || return 1
  assert_contains "$RP_CURL" '"route":"supervisor/orphan-sweep"' "route tag" || return 1
  assert_contains "$RP_CURL" '"release":"' "release tag" || return 1
  assert_contains "$RP_CURL" "orphan sweep failed (exit 3)" "fixed message" || return 1
  assert_contains "$RP_CURL" "https://hooks.example.invalid/T/B/x" "and posted to Slack" || return 1
  assert_not_contains "$RP_CURL" "PIPELINE_AGENT" "no process environment leaves the host" || return 1
  rp_obs_run 0 "END pid=7 age=950s procs=4 args=npm test
END pid=8 age=4000s procs=2 args=next-server"
  assert_contains "$RP_CURL" "ended 2 leftover process tree(s), oldest 4000s" "one Slack line with count and oldest age" || return 1
  assert_not_contains "$RP_CURL" "sentry.example.invalid" "a working sweep sends no error" || return 1
  rp_obs_run 0 ""
  assert_eq "$RP_CURL" "" "a sweep that ended nothing is silent" || return 1
}

for t in $(declare -F | awk '{print $3}' | grep '^test_rp_'); do run_test "$t"; done
