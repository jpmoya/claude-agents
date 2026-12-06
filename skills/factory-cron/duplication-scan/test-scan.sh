#!/usr/bin/env bash
# Plain-bash test for scan.sh (no bats, same stubbing convention as tests/ci-metrics.sh):
# a fake `gh` on PATH returning canned JSON, a call-count file to verify call count.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/scan.sh"
fails=0

chk() {
  local name="$1"; local cond="$2"
  if eval "$cond"; then echo "ok   - $name"; else echo "FAIL - $name"; fails=$((fails+1)); fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
B=$TMP/bin; S=$TMP/state; CALLS=$TMP/gh-calls
mkdir -p "$B" "$S"
: > "$CALLS"

FIXTURE='[{"number":42,"title":"dup helper","mergedAt":"2026-12-05T01:00:00Z","url":"https://x/42","author":{"login":"bot"},"headRefName":"feat/dup-helper"}]'

cat > "$B/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CALLS"
if [ "\${GH_STUB_FAIL:-}" = "1" ]; then
  echo "gh: HTTP 500: Internal Server Error" >&2
  exit 1
fi
if [ "\${GH_STUB_EMPTY:-}" = "1" ]; then
  echo '[]'
else
  cat <<'JSON'
$FIXTURE
JSON
fi
EOF
chmod +x "$B/gh"

export PATH="$B:$PATH"
export DUP_SCAN_STATE_DIR="$S"
NOW=1765000000   # fixed clock for the whole suite
REPO="acme/widgets"

# ---- since, no state file -> ~24h ago ----
out=$(DUP_SCAN_NOW=$NOW "$SCRIPT" "$REPO" since)
expected=$(jq -rn --argjson n "$NOW" '($n-86400)|todate')
chk "since: no state file defaults to 24h ago" "[ '$out' = '$expected' ]"

# ---- since, existing state file -> exact value ----
jq -n '{last_scan_at:"2020-01-01T00:00:00Z"}' > "$S/${REPO//\//-}.json"
out=$("$SCRIPT" "$REPO" since)
chk "since: existing state file returns its exact last_scan_at" "[ '$out' = '2020-01-01T00:00:00Z' ]"

# ---- diffs, non-empty -> printed verbatim, exactly one gh call ----
: > "$CALLS"
out=$(DUP_SCAN_NOW=$NOW "$SCRIPT" "$REPO" diffs)
chk "diffs: prints the PR list verbatim" "[ \"\$(echo \"\$out\" | jq -c .)\" = \"\$(echo '$FIXTURE' | jq -c .)\" ]"
chk "diffs: exactly one gh call" "[ \$(wc -l < '$CALLS' | tr -d ' ') -eq 1 ]"
chk "diffs: gh call carries merged:>=<since>" "grep -q 'merged:>=2020-01-01T00:00:00Z' '$CALLS'"
chk "diffs: gh call requests headRefName" "grep -q 'headRefName' '$CALLS'"

# ---- diffs, empty -> [] exit 0 ----
: > "$CALLS"
out=$(GH_STUB_EMPTY=1 "$SCRIPT" "$REPO" diffs)
rc=$?
chk "diffs: empty list prints []" "[ '$out' = '[]' ]"
chk "diffs: empty list exits 0" "[ $rc -eq 0 ]"

# ---- diffs, gh failure -> propagates as non-zero, never swallowed into [] ----
out=$(GH_STUB_FAIL=1 "$SCRIPT" "$REPO" diffs 2>/dev/null); rc=$?
chk "diffs: gh failure is not swallowed into []" "[ '$out' != '[]' ]"
chk "diffs: gh failure exits non-zero" "[ $rc -ne 0 ]"

# ---- mark-done -> writes a new, current-ish last_scan_at, different from prior ----
jq -n '{last_scan_at:"2020-01-01T00:00:00Z"}' > "$S/${REPO//\//-}.json"
"$SCRIPT" "$REPO" mark-done
new_val=$(jq -r '.last_scan_at' "$S/${REPO//\//-}.json")
chk "mark-done: value changed from the seeded one" "[ '$new_val' != '2020-01-01T00:00:00Z' ]"
new_epoch=$(jq -rn --arg t "$new_val" '$t|fromdateiso8601')
real_now=$(date -u +%s)
diff=$(( real_now > new_epoch ? real_now - new_epoch : new_epoch - real_now ))
chk "mark-done: value is within 120s of actual now" "[ $diff -le 120 ]"

# ---- usage errors ----
out=$("$SCRIPT" 2>&1 1>/dev/null); rc=$?
chk "no args: usage to stderr, exit 1" "[ $rc -eq 1 ] && echo '$out' | grep -qi usage"

out=$("$SCRIPT" "$REPO" 2>&1 1>/dev/null); rc=$?
chk "missing subcommand: usage to stderr, exit 1" "[ $rc -eq 1 ] && echo '$out' | grep -qi usage"

out=$("$SCRIPT" "$REPO" bogus 2>&1 1>/dev/null); rc=$?
chk "bad subcommand: usage to stderr, exit 1" "[ $rc -eq 1 ] && echo '$out' | grep -qi usage"

out=$("$SCRIPT" notarepo since 2>&1 1>/dev/null); rc=$?
chk "malformed repo arg: usage to stderr, exit 1" "[ $rc -eq 1 ] && echo '$out' | grep -qi usage"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; else echo "$fails FAILED"; fi
exit $fails
