# claude-agents#835 — spec_pm_markers_json must count a PM routing marker only when it was posted
# AFTER the latest REJECTED needs-spec comment (product-manager or fullstack-developer). The guard was
# counting every PM marker in the whole comment history regardless of order, so a fast-lane PM READY
# posted before a later developer needs-spec REJECTED permanently blocked the spec re-run (incident:
# Benjis-Plants/benjis-ops-tool#2977, parked ~28h with no spec run).
#
# Unit-level: extracts the shipped spec_pm_markers_json from supervisor.sh (sed range, same pattern as
# test-decision-resolves-position.sh / test-orchestrator-gate.sh) and feeds it synthetic
# `gh issue view --json comments`-shaped JSON on stdin — no gh, no claude, no whole-tick simulation.
# Every function/variable here is prefixed spo_ / SPO_.

HERE_SPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SPO_ROOT=$(cd "$HERE_SPO/../../.." && pwd)
SUP_SPO="$HERE_SPO/../supervisor.sh"
. "$SPO_ROOT/hooks/pipeline-markers.sh"

# Extract just spec_pm_markers_json from the shipped file and define it in this shell.
eval "$(sed -n '/^spec_pm_markers_json() {/,/^}/p' "$SUP_SPO")"

# spo_run <comments-json-array> → spec_pm_markers_json's stdout, trimmed
spo_run() {
  printf '{"comments":%s}' "$1" | spec_pm_markers_json
}

# -------------------------------------------------------------------------------------------- (a) the bug case
test_spo_pm_ready_before_a_later_dev_rejected_needs_spec_counts_zero() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: fast"},
    {"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"}
  ]')
  assert_eq "$got" "0" "#835 AC3/bug case: PM READY posted before a later developer needs-spec REJECTED does not block the re-spec" || return 1
}

test_spo_pm_ready_before_a_later_pm_rejected_needs_spec_also_counts_zero() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: fast"},
    {"body":"**[product-manager] REJECTED**\nReason: needs-spec"}
  ]')
  assert_eq "$got" "0" "#835: same ordering rule when the later REJECTED needs-spec is itself from product-manager" || return 1
}

# -------------------------------------------------------------------------------------------- (b) unchanged default
test_spo_pm_ready_with_no_rejected_at_all_counts_as_before() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: full"}
  ]')
  assert_eq "$got" "1" "#835 AC4: a PM READY with no needs-spec REJECTED anywhere still blocks (unchanged default)" || return 1
}

test_spo_two_pm_markers_no_rejected_count_both() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] BLOCKED**\nBlocked on: other — x"},
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: full"}
  ]')
  assert_eq "$got" "2" "#835: with no rejection in history, every PM marker still counts, unchanged" || return 1
}

test_spo_pm_marker_posted_after_the_rejection_still_blocks() {
  local got
  got=$(spo_run '[
    {"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"},
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: fast"}
  ]')
  assert_eq "$got" "1" "#835: a PM marker posted AFTER the needs-spec REJECTED still blocks a relaunch" || return 1
}

# -------------------------------------------------------------------------------------------- (c) loop-stop unchanged, any order
test_spo_two_rejected_needs_spec_still_adds_one_pm_ready_before_both() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] READY FOR ENGINEERING**\nUI change: no\nLane: fast"},
    {"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"},
    {"body":"**[product-manager] REJECTED**\nReason: needs-spec"}
  ]')
  assert_eq "$got" "1" "#835 AC2: two needs-spec REJECTEDs still stop the loop (+1), stale PM READY before them contributes nothing extra" || return 1
}

test_spo_two_rejected_needs_spec_with_no_pm_marker_at_all() {
  local got
  got=$(spo_run '[
    {"body":"**[product-manager] REJECTED**\nReason: needs-spec"},
    {"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"}
  ]')
  assert_eq "$got" "1" "#835 AC2: the loop-stop term fires on two needs-spec REJECTEDs alone, order-independent" || return 1
}

test_spo_two_rejected_needs_spec_reverse_author_order() {
  local got
  got=$(spo_run '[
    {"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"},
    {"body":"**[product-manager] REJECTED**\nReason: needs-spec"}
  ]')
  assert_eq "$got" "1" "#835 AC2: loop-stop fires regardless of which author rejected first" || return 1
}

# -------------------------------------------------------------------------------------------- misc guards
test_spo_no_comments_at_all_counts_zero() {
  local got; got=$(spo_run '[]')
  assert_eq "$got" "0" "#835: an issue with no comments counts zero" || return 1
}

test_spo_single_needs_spec_rejected_only_counts_zero() {
  local got
  got=$(spo_run '[{"body":"**[fullstack-developer] REJECTED**\nReason: needs-spec"}]')
  assert_eq "$got" "0" "#835: a lone needs-spec REJECTED with no PM marker at all counts zero (PM is free to run)" || return 1
}

run_test test_spo_pm_ready_before_a_later_dev_rejected_needs_spec_counts_zero
run_test test_spo_pm_ready_before_a_later_pm_rejected_needs_spec_also_counts_zero
run_test test_spo_pm_ready_with_no_rejected_at_all_counts_as_before
run_test test_spo_two_pm_markers_no_rejected_count_both
run_test test_spo_pm_marker_posted_after_the_rejection_still_blocks
run_test test_spo_two_rejected_needs_spec_still_adds_one_pm_ready_before_both
run_test test_spo_two_rejected_needs_spec_with_no_pm_marker_at_all
run_test test_spo_two_rejected_needs_spec_reverse_author_order
run_test test_spo_no_comments_at_all_counts_zero
run_test test_spo_single_needs_spec_rejected_only_counts_zero
