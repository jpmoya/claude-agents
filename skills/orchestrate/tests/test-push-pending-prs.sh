# push-pending-prs.sh — the status page's Pending PRs tab collector (GET /prs). One `gh pr list` per repo in the repo list,
# a snapshot grouped by the repo in each PR's own URL, POSTed to the URL derived from STATUS_PUSH_URL ("…/beat" -> "…/prs/push")
# with the bearer token. Fired from the supervisor tick only where PENDING_PRS_PUSH_ENABLED=1, throttled by its own stamps.
# Fakes for gh and curl sit in the sandbox HOME's .local/bin (first on config.sh's PATH). Placeholder repo names only.

HERE_PPR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PPR_SCRIPT="$HERE_PPR/../push-pending-prs.sh"

# ppr_setup — sandbox HOME + PIPE, a two-repo list (plus an alias of the first and a non-repo line), fake gh and curl.
#   $PPR_HOME/gh-fail-<owner>_<repo>   that repo's `gh pr list` exits 1
#   $PPR_HOME/gh-out-<owner>_<repo>    that repo's JSON answer (default [])
#   $PPR_HOME/curl-http                the -w status the fake curl prints (default 204)
ppr_setup() {
  PPR_HOME=$(new_home); PPR_PIPE=$(new_pipe)
  mkdir -p "$PPR_HOME/.local/bin"
  : > "$PPR_HOME/gh-calls.log"; : > "$PPR_HOME/curl-args.log"
  cat > "$PPR_HOME/.local/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/gh-calls.log"
repo=""; prev=""
for a in "$@"; do [ "$prev" = "--repo" ] && repo=$a; prev=$a; done
key=$(printf '%s' "$repo" | tr '/' '_')
[ -f "$HOME/gh-fail-$key" ] && { echo "HTTP 502 leaked-fixture-output" >&2; exit 1; }
if [ -f "$HOME/gh-out-$key" ]; then cat "$HOME/gh-out-$key"; else echo '[]'; fi
STUB
  cat > "$PPR_HOME/.local/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" >> "$HOME/curl-args.log"
cat > "$HOME/curl-body.json"
printf '%s' "$(cat "$HOME/curl-http" 2>/dev/null || echo 204)"
STUB
  chmod +x "$PPR_HOME/.local/bin/gh" "$PPR_HOME/.local/bin/curl"
  printf '# fixture list\nowner-a/project-a\nowner-a/project-a-old\nowner-b/project-b  \nSLOTS=4\n' > "$PPR_HOME/repos"
  printf 'STATUS_PUSH_URL="https://example.invalid/beat"\nSTATUS_PUSH_TOKEN="fixture-token-value"\nPENDING_PRS_PUSH_ENABLED=1\n' \
    > "$PPR_HOME/.claude/pipeline/config.local.sh"
}
ppr_pr() {  # ppr_pr <owner/repo> <number> [extra json fields] — one `gh pr list` item
  printf '{"number":%s,"title":"Title %s","url":"https://github.com/%s/pull/%s","author":{"login":"dev-one","is_bot":false},"createdAt":"2026-12-01T09:00:00Z","isDraft":false,"reviewDecision":"","statusCheckRollup":[]%s}' \
    "$2" "$2" "$1" "$2" "${3:-}"
}
ppr_run() {  # ppr_run [args...] — one run in the sandbox; sets PPR_RC, PPR_OUT
  PPR_OUT=$(env -u PENDING_PRS_PUSH_TEST_DISABLE HOME="$PPR_HOME" PIPE="$PPR_PIPE" LOGDIR="$PPR_HOME/logs/pipeline" PATH="/usr/bin:/bin" \
    PENDING_PRS_REPOS_FILE="$PPR_HOME/repos" GH_BUDGET_ENABLED=0 ${PPR_EXTRA_ENV:-} /bin/bash "$PPR_SCRIPT" "$@" 2>&1); PPR_RC=$?
}
ppr_gh_calls() { grep -c . "$PPR_HOME/gh-calls.log" 2>/dev/null | head -1; }
ppr_posted() { [ -s "$PPR_HOME/curl-args.log" ] && echo yes || echo no; }
ppr_done() { rm -rf "$PPR_HOME" "$PPR_PIPE"; }

test_ppr_disabled_is_a_silent_noop() {
  ppr_setup
  printf 'STATUS_PUSH_URL="https://example.invalid/beat"\nSTATUS_PUSH_TOKEN="fixture-token-value"\n' > "$PPR_HOME/.claude/pipeline/config.local.sh"
  ppr_run
  local calls posted; calls=$(ppr_gh_calls); posted=$(ppr_posted); ppr_done
  assert_exit0 "$PPR_RC" "disabled -> exit 0" || return 1
  assert_eq "$PPR_OUT" "" "disabled -> silent" || return 1
  assert_eq "$calls" "0" "disabled -> no gh call" || return 1
  assert_eq "$posted" "no" "disabled -> nothing posted" || return 1
}

test_ppr_unconfigured_is_a_silent_noop() {
  ppr_setup
  printf 'PENDING_PRS_PUSH_ENABLED=1\n' > "$PPR_HOME/.claude/pipeline/config.local.sh"
  ppr_run
  local calls posted; calls=$(ppr_gh_calls); posted=$(ppr_posted); ppr_done
  assert_exit0 "$PPR_RC" "no push URL/token -> exit 0" || return 1
  assert_eq "$calls" "0" "no push URL/token -> no gh call" || return 1
  assert_eq "$posted" "no" "no push URL/token -> nothing posted" || return 1
}

test_ppr_one_gh_call_per_repo_and_posts_grouped_snapshot() {
  ppr_setup
  # project-a-old is an alias of project-a: it answers with project-a's PRs (URLs on project-a), which must not appear twice.
  printf '[%s,%s]' "$(ppr_pr owner-a/project-a 7 ',"statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE","name":"secret-job-name"}]')" \
    "$(ppr_pr owner-a/project-a 9 ',"isDraft":true,"reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""}]')" \
    > "$PPR_HOME/gh-out-owner-a_project-a"
  cp "$PPR_HOME/gh-out-owner-a_project-a" "$PPR_HOME/gh-out-owner-a_project-a-old"
  printf '[%s]' "$(ppr_pr owner-b/project-b 3 ',"reviewDecision":"CHANGES_REQUESTED","statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","state":"SUCCESS"}]')" \
    > "$PPR_HOME/gh-out-owner-b_project-b"
  ppr_run
  local calls args body summary
  calls=$(cat "$PPR_HOME/gh-calls.log"); args=$(cat "$PPR_HOME/curl-args.log"); body=$(cat "$PPR_HOME/curl-body.json" 2>/dev/null)
  summary=$(printf '%s' "$body" | jq -c '[.repos[] | {repo, prs: [.prs[] | [.number, .ci_status, .review_state, .is_draft, .author]]}]' 2>/dev/null)
  local ok_stamp=absent; [ -s "$PPR_PIPE/pending-prs/last-ok" ] && ok_stamp=present
  ppr_done
  assert_exit0 "$PPR_RC" "configured, 204 -> exit 0" || return 1
  assert_eq "$(printf '%s\n' "$calls" | grep -c .)" "3" "one gh call per listed repo (SLOTS= and comments skipped)" || return 1
  assert_contains "$calls" "pr list --repo owner-b/project-b --state open --limit 100 --json number,title,url,author,createdAt,isDraft,reviewDecision,statusCheckRollup" \
    "a single pr list carries the CI rollup and review decision (no per-PR call)" || return 1
  assert_contains "$args" "https://example.invalid/prs/push" "posts to the derived /prs/push URL" || return 1
  assert_contains "$args" "Authorization: Bearer fixture-token-value" "carries the bearer token" || return 1
  assert_eq "$summary" '[{"repo":"owner-a/project-a","prs":[[7,"failing","none",false,"dev-one"],[9,"pending","approved",true,"dev-one"]]},{"repo":"owner-b/project-b","prs":[[3,"passing","changes_requested",false,"dev-one"]]}]' \
    "grouped by the repo in each PR's URL, alias deduped, statuses reduced to enums" || return 1
  assert_not_contains "$body" "secret-job-name" "raw check names never leave the host" || return 1
  assert_contains "$body" '"generated_at":"' "snapshot carries generated_at" || return 1
  assert_eq "$ok_stamp" "present" "a successful push stamps last-ok" || return 1
}

test_ppr_a_failing_repo_posts_nothing() {
  ppr_setup
  touch "$PPR_HOME/gh-fail-owner-b_project-b"
  ppr_run
  local posted log; posted=$(ppr_posted); log=$(cat "$PPR_HOME/logs/pipeline/pending-prs-push.log" 2>/dev/null); ppr_done
  assert_eq "$PPR_RC" "1" "a gh read fails -> exit 1" || return 1
  assert_eq "$posted" "no" "a gh read fails -> nothing posted (a partial snapshot would wipe that repo's PRs)" || return 1
  assert_contains "$log" "failed step=gh-pr-list repo=owner-b/project-b" "one log line naming the step and repo" || return 1
  assert_not_contains "$log$PPR_OUT" "leaked-fixture-output" "gh's own output is never logged or printed" || return 1
}

test_ppr_non_204_fails_loudly_without_stamping() {
  ppr_setup
  echo 400 > "$PPR_HOME/curl-http"
  ppr_run
  local ok_stamp=absent; [ -s "$PPR_PIPE/pending-prs/last-ok" ] && ok_stamp=present
  local log; log=$(cat "$PPR_HOME/logs/pipeline/pending-prs-push.log" 2>/dev/null); ppr_done
  assert_eq "$PPR_RC" "1" "status page refuses -> exit 1" || return 1
  assert_contains "$PPR_OUT" "status page answered 400" "names the refusal on stderr" || return 1
  assert_eq "$ok_stamp" "absent" "a refused push does not count as done" || return 1
  assert_not_contains "$log$PPR_OUT" "fixture-token-value" "the token is never logged or printed" || return 1
}

test_ppr_throttles_successes_and_retries() {
  ppr_setup
  ppr_run
  assert_eq "$(ppr_gh_calls)" "3" "first run reads every repo" || { ppr_done; return 1; }
  ppr_run
  assert_eq "$(ppr_gh_calls)" "3" "a second run inside the interval makes no gh call" || { ppr_done; return 1; }
  ppr_run --now
  assert_eq "$(ppr_gh_calls)" "6" "--now skips the throttle" || { ppr_done; return 1; }
  # a failed attempt backs off for the retry window, not the full interval
  rm -f "$PPR_PIPE/pending-prs/last-ok"; date +%s > "$PPR_PIPE/pending-prs/last-attempt"
  ppr_run
  assert_eq "$(ppr_gh_calls)" "6" "inside the retry window after a failure -> no gh call" || { ppr_done; return 1; }
  PPR_EXTRA_ENV="PENDING_PRS_PUSH_RETRY_SECS=0" ppr_run
  local calls; calls=$(ppr_gh_calls); ppr_done
  assert_eq "$calls" "9" "after the retry window it tries again" || return 1
}

test_ppr_dry_run_prints_without_posting_or_stamping() {
  ppr_setup
  printf '' > "$PPR_HOME/.claude/pipeline/config.local.sh"   # dry-run needs no flag and no push config
  printf '[%s]' "$(ppr_pr owner-b/project-b 3)" > "$PPR_HOME/gh-out-owner-b_project-b"
  ppr_run --dry-run
  local posted stamps; posted=$(ppr_posted); stamps=$(ls "$PPR_PIPE/pending-prs" 2>/dev/null | wc -l | tr -d ' '); ppr_done
  assert_exit0 "$PPR_RC" "--dry-run -> exit 0" || return 1
  assert_contains "$PPR_OUT" '"repo":"owner-b/project-b","prs":[{"number":3,"title":"Title 3","url":"https://github.com/owner-b/project-b/pull/3","author":"dev-one","created_at":"2026-12-01T09:00:00Z","ci_status":"none","review_state":"none","is_draft":false}]' \
    "--dry-run prints the snapshot (a PR with no checks reads none)" || return 1
  assert_contains "$PPR_OUT" '"repo":"owner-a/project-a","prs":[]' "a repo with no open PRs keeps an empty section" || return 1
  assert_eq "$posted" "no" "--dry-run posts nothing" || return 1
  assert_eq "$stamps" "0" "--dry-run writes no stamp" || return 1
}

test_ppr_usage_error() {
  ppr_setup; ppr_run --bogus; ppr_done
  assert_eq "$PPR_RC" "2" "unknown flag -> exit 2" || return 1
}

test_ppr_the_test_harness_marker_beats_an_enabled_host_config() {
  ppr_setup
  PPR_EXTRA_ENV="PENDING_PRS_PUSH_TEST_DISABLE=1" ppr_run
  local calls; calls=$(ppr_gh_calls); ppr_done
  assert_eq "$calls" "0" "run-tests.sh's PENDING_PRS_PUSH_TEST_DISABLE=1 wins over config.local.sh's PENDING_PRS_PUSH_ENABLED=1" || return 1
  assert_contains "$(grep -n 'PENDING_PRS_PUSH' "$HERE_PPR/run-tests.sh")" "PENDING_PRS_PUSH_TEST_DISABLE=1" "the runner exports the marker" || return 1
}

test_ppr_wired_into_the_supervisor_tick_rotation_and_docs() {
  local line
  line=$(grep -n 'push-pending-prs.sh' "$HERE_PPR/../supervisor.sh")
  assert_contains "$line" 'PENDING_PRS_PUSH_ENABLED' "the tick calls it only when the flag is on" || return 1
  assert_contains "$line" '9>&-' "backgrounded without the tick's lock fd" || return 1
  assert_contains "$(cat "$HERE_PPR/../rotate-logs.sh")" 'pending-prs-push.log' "its log is rotated" || return 1
  assert_contains "$(cat "$HERE_PPR/../config.local.example.sh")" 'PENDING_PRS_PUSH_ENABLED=1' "the host opt-in is documented" || return 1
  assert_contains "$(cat "$HERE_PPR/../../../status-page/README.md")" 'push-pending-prs.sh' "the status page README describes the tab" || return 1
}

run_test test_ppr_disabled_is_a_silent_noop
run_test test_ppr_unconfigured_is_a_silent_noop
run_test test_ppr_one_gh_call_per_repo_and_posts_grouped_snapshot
run_test test_ppr_a_failing_repo_posts_nothing
run_test test_ppr_non_204_fails_loudly_without_stamping
run_test test_ppr_throttles_successes_and_retries
run_test test_ppr_dry_run_prints_without_posting_or_stamping
run_test test_ppr_usage_error
run_test test_ppr_the_test_harness_marker_beats_an_enabled_host_config
run_test test_ppr_wired_into_the_supervisor_tick_rotation_and_docs
