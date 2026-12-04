#!/usr/bin/env bash
# Plain-bash test for pr-digest.sh (no bats, same convention as skills/orchestrate/tests).
# Stubs `gh` with a fixture so the test runs with no network and no real GitHub call.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0

run_test() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "ok - $name"
  else
    echo "FAIL - $name"
    echo "  expected: $expected"
    echo "  actual:   $actual"
    fail=1
  fi
}

TMPDIR_FAKE=$(mktemp -d)
trap 'rm -rf "$TMPDIR_FAKE"' EXIT

# Fake `gh` on PATH: returns one fixed fixture regardless of repo, so the three REPOS loop
# iterations each get the same payload — enough to exercise every jq branch once.
cat > "$TMPDIR_FAKE/gh" <<'EOF'
#!/usr/bin/env bash
cat <<'JSON'
[
  {"number":1,"title":"no checks yet","createdAt":"2026-01-01T00:00:00Z","isDraft":false,"reviewDecision":"","statusCheckRollup":[]},
  {"number":2,"title":"all green","createdAt":"2026-01-01T00:00:00Z","isDraft":false,"reviewDecision":"APPROVED","statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED","state":null},{"conclusion":"SKIPPED","status":"COMPLETED","state":null}]},
  {"number":3,"title":"one red","createdAt":"2026-01-01T00:00:00Z","isDraft":true,"reviewDecision":null,"statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED","state":null},{"conclusion":"FAILURE","status":"COMPLETED","state":null}]},
  {"number":4,"title":"still running","createdAt":"2026-01-01T00:00:00Z","isDraft":false,"reviewDecision":"REVIEW_REQUIRED","statusCheckRollup":[{"conclusion":null,"status":"IN_PROGRESS","state":null}]}
]
JSON
EOF
chmod +x "$TMPDIR_FAKE/gh"

out=$(PATH="$TMPDIR_FAKE:$PATH" bash "$HERE/pr-digest.sh" 2>&1)

run_test "no-checks PR reports CI: NONE" "pass" "$(echo "$out" | grep -q '#1 no checks yet — CI: NONE, review: PENDING' && echo pass || echo fail)"
run_test "all-green PR reports CI: GREEN and carries review decision" "pass" "$(echo "$out" | grep -q '#2 all green — CI: GREEN, review: APPROVED' && echo pass || echo fail)"
run_test "one-red PR reports CI: RED and the [draft] tag" "pass" "$(echo "$out" | grep -q '#3 one red \[draft\] — CI: RED, review: PENDING' && echo pass || echo fail)"
run_test "in-progress PR reports CI: PENDING" "pass" "$(echo "$out" | grep -q '#4 still running — CI: PENDING, review: REVIEW_REQUIRED' && echo pass || echo fail)"
run_test "header line names the repo and PR count" "pass" "$(echo "$out" | grep -q '^\*jpmoya/claude-agents\* — 4 open PRs$' && echo pass || echo fail)"

exit $fail
