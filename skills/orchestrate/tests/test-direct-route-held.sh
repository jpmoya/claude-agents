# claude-agents#882 — the supervisor never resumes or launches a run of a direct-route repo (DIRECT_ROUTE_REPOS, config.sh), even
# when its run state predates the switch (Benjis-Plants/benjis-field-services#8: a loop-cap hold resumed by a [delivery-lead]
# DECISION, queued and launched after the repo went direct-route).
#   (a) held loop-cap run of a direct-route repo + a qualifying DECISION -> no NOTE, .held kept, no queue file, no launch, one skip line
#   (b) a queue entry for a direct-route repo -> do_launch refuses before the claim comment and the spawn, the entry is dropped
#   (c) controls: the same fixtures with an app repo still resume (a) and launch (b)
# Harness: the lc_* loop-cap fixture shape (test-loopcap-resume-comment-id.sh) over the ar2/sq helpers, with a gh wrapper that answers
# `gh api repos/{owner}/{repo} --jq .full_name` with the fixture's name (the ar2 stub returns an issue object there). Prefix drh_ / DRH_.

HERE_DRH=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if ! declare -f ar2_fixture >/dev/null 2>&1; then
  eval "drh_real_$(declare -f run_test)"
  run_test() { :; }
  . "$HERE_DRH/test-supervisor-auto-retry.sh"
  eval "$(declare -f drh_real_run_test | sed '1s/drh_real_run_test/run_test/')"
fi

DRH_DIRECT="Benjis-Plants/benjis-field-services"   # in DIRECT_ROUTE_REPOS (config.sh, #877)
DRH_APP="project-a/repo-a"

# drh_env <owner/repo> — free slots, issue #42 in a checkout whose origin (and REST full_name) is <owner/repo>
drh_env() {
  sq_env open; sq_free_slots; ar2_install_gh
  rm -rf "$SQ_REPO"; fixture_repo "$SQ_REPO" "$1"
  echo "$1" > "$SQ_GH/gh-name-with-owner"
  mv "$SQ_GH/gh" "$SQ_GH/gh-ar2"
  cat > "$SQ_GH/gh" <<'GH_EOF'
#!/bin/bash
HERE=$(cd "$(dirname "$0")" && pwd)
case "$*" in
  "api repos/{owner}/{repo} --jq .full_name"*)
    printf '%s\n' "$*" >> "$HERE/gh-calls.log"; cat "$HERE/gh-name-with-owner"; exit 0 ;;
  "api repos/"*"/issues/42/comments -f body="*)
    printf '%s\n' "$*" >> "$HERE/gh-calls.log"; echo '{}'; exit 0 ;;
  "api repos/"*"/issues/42/comments"*)
    printf '%s\n' "$*" >> "$HERE/gh-calls.log"
    jq -c 'map({id: .id, body: .body, created_at: .createdAt, user: {login: "x"}})' "$HERE/drh-comments.json" 2>/dev/null || echo '[]'; exit 0 ;;
  "issue comment"*)
    printf '%s\n' "$*" >> "$HERE/gh-calls.log"; exit 0 ;;
esac
exec "$HERE/gh-ar2" "$@"
GH_EOF
  chmod +x "$SQ_GH/gh"
  echo '[]' > "$SQ_GH/drh-comments.json"
  : > "$SQ_PIPE/claude.calls"
}

# drh_held_loopcap — run #42 parked on a loop-cap hold, with a [delivery-lead] DECISION (id 200) above the IMPLEMENTED gate (id 100)
drh_held_loopcap() {
  mk_held "$SQ_PIPE" 42 "$SQ_REPO"
  printf 'FAIL\n' > "$(rkp "$SQ_PIPE/orch-42.marker")"
  mkdir -p "$SQ_HOME/.claude/pipeline"
  printf '{"issue":42,"event":"validate","result":"fail","stage":"loop-cap","ts":"2026-01-01T00:00:00Z"}\n' > "$SQ_HOME/.claude/pipeline/runs.jsonl"
  jq -nc '[{id:100, body:"**[fullstack-developer] IMPLEMENTED**", createdAt:"2026-12-02T12:00:00Z"},
           {id:200, body:"**[delivery-lead] DECISION**\nResolves: x", createdAt:"2026-12-02T18:45:14Z"}]' > "$SQ_GH/drh-comments.json"
}

# drh_queue — a queue entry for #42 (no .held), as a loop-cap resume / auto-retry / auto-restart leaves it
drh_queue() {
  local k; k=$(rk "$SQ_REPO" 42)
  mkdir -p "$SQ_PIPE/queue"
  jq -nc --arg r "$SQ_REPO" '{issue:"42", repo:$r, extra:"", reason:"queued", queued_at:"2026-12-02T18:57:17Z", not_before:0}' > "$SQ_PIPE/queue/orch-$k.json"
  DRH_QF="$SQ_PIPE/queue/orch-$k.json"
}

drh_queue_files() { ls "$SQ_PIPE/queue"/orch-*.json 2>/dev/null | wc -l | tr -d ' '; }
drh_settle() { local i; for i in $(seq 1 25); do [ -s "$SQ_PIPE/claude.calls" ] && break; sleep 0.02; done; sleep 0.2; wc -l < "$SQ_PIPE/claude.calls" | tr -d ' '; }

# ---- (a) held direct-route run: nothing resumes it ----
test_drh_held_direct_route_run_with_decision_is_never_resumed() {
  drh_env "$DRH_DIRECT"; drh_held_loopcap
  ar2_tick
  local n h q calls log rc=0
  n=$(drh_settle); h=$(ar2_held); q=$(drh_queue_files); calls=$(gh_calls "$SQ_GH"); log=$(sq_log)
  sq_cleanup
  assert_eq "$n" "0" "#882: a held direct-route run is never launched" || rc=1
  assert_eq "$h" "present" "#882: its .held file is kept" || rc=1
  assert_eq "$q" "0" "#882: no queue file is written for it" || rc=1
  assert_not_contains "$calls" "loop-cap hold resumed" "#882: no loop-cap resume NOTE" || rc=1
  assert_not_contains "$calls" "issue comment" "#882: no comment of any kind on the issue" || rc=1
  assert_not_contains "$calls" "issues/42/comments" "#882: the issue is not even read (skipped before the resume checks)" || rc=1
  assert_not_contains "$log" "[loopcap-resume] #42" "#882: no [loopcap-resume] line" || rc=1
  assert_contains "$log" "[held-skip] held run(s) of direct-route repos skipped, never resumed by the supervisor: #42" "#882: the skip is logged in one summary line" || rc=1
  return $rc
}

# ---- (b) queued direct-route entry: do_launch refuses and drops it ----
test_drh_queued_direct_route_entry_is_dropped_not_launched() {
  drh_env "$DRH_DIRECT"; drh_queue
  ar2_tick
  local n calls log qf=$DRH_QF rc=0
  n=$(drh_settle); calls=$(gh_calls "$SQ_GH"); log=$(sq_log)
  [ -e "$qf" ] && qf=present || qf=absent
  local pidf; pidf=$(ls "$SQ_PIPE"/orch-*-42.pid 2>/dev/null | head -1)
  sq_cleanup
  assert_eq "$n" "0" "#882: the queued direct-route run is never launched" || rc=1
  assert_eq "$qf" "absent" "#882: its queue entry is dropped" || rc=1
  assert_eq "$pidf" "" "#882: no pid file is reserved for it" || rc=1
  assert_not_contains "$calls" "claim:" "#882: no claim comment is posted" || rc=1
  assert_not_contains "$log" "[launch] #42" "#882: no [launch] line" || rc=1
  assert_contains "$log" "[launch-skip] #42 — $DRH_DIRECT is a direct-route repo, never launched by the supervisor (#882)" "#882: the refusal is logged" || rc=1
  return $rc
}

# ---- (c) controls: an app repo resumes and launches through the same fixtures ----
test_drh_control_held_app_repo_run_still_resumes_and_launches() {
  drh_env "$DRH_APP"; drh_held_loopcap
  ar2_tick
  local n calls log rc=0
  n=$(ar2_launches); calls=$(gh_calls "$SQ_GH"); log=$(sq_log)
  sq_cleanup
  assert_eq "$n" "1" "#882 control: a held app-repo run with a decision resumes and launches once" || rc=1
  assert_contains "$calls" "loop-cap hold resumed" "#882 control: the resume NOTE is posted" || rc=1
  assert_not_contains "$log" "direct-route" "#882 control: nothing is skipped as direct-route" || rc=1
  return $rc
}
test_drh_control_queued_app_repo_entry_still_launches() {
  drh_env "$DRH_APP"; drh_queue
  ar2_tick
  local n calls qf=$DRH_QF rc=0
  n=$(ar2_launches); calls=$(gh_calls "$SQ_GH")
  [ -e "$qf" ] && qf=present || qf=absent
  sq_cleanup
  assert_eq "$n" "1" "#882 control: a queued app-repo entry launches" || rc=1
  assert_eq "$qf" "absent" "#882 control: its queue entry is consumed" || rc=1
  assert_contains "$calls" "claim:" "#882 control: the claim comment is posted as before" || rc=1
  return $rc
}

echo "-- direct-route repos: held runs and the launch funnel (issue #882)"
run_test test_drh_held_direct_route_run_with_decision_is_never_resumed
run_test test_drh_queued_direct_route_entry_is_dropped_not_launched
run_test test_drh_control_held_app_repo_run_still_resumes_and_launches
run_test test_drh_control_queued_app_repo_entry_still_launches
