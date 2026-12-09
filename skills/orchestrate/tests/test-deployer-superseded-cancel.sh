# Issue #927 regression guard: a PR check run cancelled by its workflow's cancel-in-progress, because a newer run of
# the same workflow file started on the same head, is superseded, not failed (sales tool PR #1918, head d513b0a5:
# `user-facing-change` cancelled in suite 128970745998, green in 128970839622). The Checks gate reuses the staging
# deploy rule's "superseded, not failed" reading; a cancel with no newer same-workflow run still blocks, a newer run
# still in flight is pending, and the floor rule is untouched.
# Reads agents/deployer.md only; no network.

HERE_DSC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEPLOYER_DSC="$HERE_DSC/../../../agents/deployer.md"

# The Checks gate bullet plus its indented sub-bullets, up to the next 3-space bullet.
dsc_gate() { awk '/^   - \*\*Checks gate/ { on=1; print; next } on && /^   - / { exit } on { print }' "$DEPLOYER_DSC"; }
# The superseded-cancel exception: from its heading to the next 5-space sub-bullet of the gate.
dsc_exception() { dsc_gate | awk '/\*\*Exception: a superseded cancel \(#927\)\.\*\*/ { on=1 } on && /^     - \*\*/ && !/superseded cancel/ { exit } on { print }'; }

test_dsc_exception_present_and_reuses_staging_wording() {
  local ex; ex=$(dsc_exception)
  [ -n "$ex" ] || { fail "deployer.md: no superseded-cancel exception in the Checks gate"; return 1; }
  assert_contains "$ex" "A \`completed cancelled\` check run is superseded, not failed" "AC2: reuses the 'superseded, not failed' wording" || return 1
  assert_contains "$ex" "the same reading as the staging deploy rule under Post-merge" "AC2: points to the staging deploy rule" || return 1
  assert_contains "$(grep -F 'it is superseded, not failed. List the target branch' "$DEPLOYER_DSC")" \
    "Step 2's Checks gate reads a PR check run cancelled the same way as superseded, not failed" "AC2: staging rule points to the gate" || return 1
}

test_dsc_same_workflow_same_head_newest() {
  local ex; ex=$(dsc_exception)
  assert_contains "$ex" "It counts as superseded only when both hold:" "AC1: both conditions required" || return 1
  assert_contains "$ex" "a newer run of the same workflow file exists on the same head SHA" "AC1: same workflow file, same head" || return 1
  assert_contains "$ex" "actions/runs?head_sha=<headRefOid>" "AC1: runs listed by the PR head SHA" || return 1
  assert_contains "$ex" "--jq .path" "AC1: workflow file read from the run's .path" || return 1
  assert_contains "$ex" "take the cancelled run's id from its own \`url\`" "run id from the run's own link, not a name join" || return 1
  assert_contains "$ex" "pick the **newest** run with that \`.path\`" "newest run, as the staging rule" || return 1
}

test_dsc_same_named_job_success() {
  local ex; ex=$(dsc_exception)
  assert_contains "$ex" "that newest run's job with the same check name is \`completed success\`" "AC1: same-named job success" || return 1
  assert_contains "$ex" 'select(.name=="<check name>")' "AC1: job matched by the check name" || return 1
  assert_contains "$ex" "is judged by every rule here on its own" "newer job's own check run still gated" || return 1
}

test_dsc_in_flight_is_pending_never_pass() {
  local ex wait; ex=$(dsc_exception)
  assert_contains "$ex" "is queued or running, the cancelled check counts as running for **Wait in-run**" "AC3: newer run in flight waits" || return 1
  assert_contains "$ex" "it is pending, never a pass" "AC3: never a pass" || return 1
  assert_contains "$ex" "named in \`ci_pending\`" "AC3: ends as ci_pending" || return 1
  wait=$(grep -F -- '- **Wait in-run**' "$DEPLOYER_DSC")
  assert_contains "$wait" "a cancelled check whose newest same-workflow run is still queued or running counts as running" "AC3: wait rule waits on it" || return 1
}

test_dsc_no_newer_run_still_blocks() {
  local ex ca; ex=$(dsc_exception)
  assert_contains "$ex" "A cancelled check with no newer run of its workflow file on the head" "AC4: no newer run" || return 1
  assert_contains "$ex" "blocks as \`ci_red\`, as before" "AC4: still ci_red" || return 1
  assert_contains "$ex" "is absent, cancelled or anything but \`success\`" "newer job not success still blocks" || return 1
  ca=$(dsc_gate | grep -F -- '- **Catch-all:**')
  assert_contains "$ca" "or \`cancelled\` where the superseded-cancel exception above allows it" "catch-all names the exception" || return 1
  assert_contains "$ca" "or any other \`cancelled\`, is \`ci_red\`" "catch-all: any other cancel is ci_red" || return 1
}

test_dsc_no_new_mechanism() {
  local ex; ex=$(dsc_exception)
  assert_contains "$ex" "The rule adds no timer, retry, re-run, counter or state file" "AC2: no new mechanism" || return 1
  assert_contains "$ex" "the deployer never re-runs a cancelled run" "AC2: never re-runs" || return 1
  assert_not_contains "$ex" "gh run rerun" "no re-run command" || return 1
}

test_dsc_floor_untouched() {
  local floor; floor=$(dsc_gate | grep -F -- '- **Present floor**')
  [ -n "$floor" ] || { fail "deployer.md: no 'Present floor' sub-bullet"; return 1; }
  assert_not_contains "$floor" "cancel" "AC5: floor rule does not admit cancelled runs" || return 1
  assert_not_contains "$floor" "supersed" "AC5: floor rule does not admit superseded runs" || return 1
  assert_contains "$floor" "A rollup holding only \`gitleaks\` is not green." "AC5: floor wording intact" || return 1
}

test_dsc_replay_recorded() {
  local ex; ex=$(dsc_exception)
  assert_contains "$ex" "run 47700461085 (suite 128970745998)" "AC6: replay names the cancelled run" || return 1
  assert_contains "$ex" "run 47700497919 (suite 128970839622)" "AC6: replay names the newer green run" || return 1
  assert_contains "$ex" "without 47700497919 there is no newer run of that file on the head and it blocks" "AC6: counterfactual blocks" || return 1
}

run_test test_dsc_exception_present_and_reuses_staging_wording
run_test test_dsc_same_workflow_same_head_newest
run_test test_dsc_same_named_job_success
run_test test_dsc_in_flight_is_pending_never_pass
run_test test_dsc_no_newer_run_still_blocks
run_test test_dsc_no_new_mechanism
run_test test_dsc_floor_untouched
run_test test_dsc_replay_recorded
