# push-insights.sh — the Insights tab's Mac-side push. Reads content_items over ssh (one SELECT,
# no write) and POSTs {generated_at, items} to the URL derived from STATUS_PUSH_URL
# ("…/beat" -> "…/insights/push") with the bearer token. Fail-quiet when unconfigured; --dry-run
# prints the snapshot and makes no status-page call.

HERE_PI=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PI_SCRIPT="$HERE_PI/../push-insights.sh"

# fake ssh: records its arguments, prints $PI_FAKE_ITEMS (the query result) and exits $PI_FAKE_SSH_RC.
write_fake_ssh_pi() {
  local dir=$1 argsfile=$2
  cat > "$dir/ssh" <<EOS
#!/bin/bash
printf '%s\n' "\$@" > "$argsfile"
printf '%s\n' "\${PI_FAKE_ITEMS:-[]}"
exit "\${PI_FAKE_SSH_RC:-0}"
EOS
  chmod +x "$dir/ssh"
}

# fake curl: touches a marker, records its arguments, and answers with $PI_FAKE_HTTP (the -w code).
write_fake_curl_pi() {
  local dir=$1 marker=$2 argsfile=$3
  cat > "$dir/curl" <<EOS
#!/bin/bash
touch "$marker"
printf '%s\n' "\$@" > "$argsfile"
printf '%s' "\${PI_FAKE_HTTP:-204}"
exit 0
EOS
  chmod +x "$dir/curl"
}

# run_push_insights_case <home> <marker> <ssh-args> <curl-args> [--dry-run] -> stdout+stderr, returns exit code
run_push_insights_case() {
  local home=$1 marker=$2 sshargs=$3 curlargs=$4 mode=${5:-} bindir rc
  bindir=$(mktemp -d "${TMPDIR:-/tmp}/orch-test-bin.XXXXXX")
  write_fake_ssh_pi "$bindir" "$sshargs"
  write_fake_curl_pi "$bindir" "$marker" "$curlargs"
  ( HOME="$home" PATH="$bindir:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin" "$PI_SCRIPT" $mode )
  rc=$?
  rm -rf "$bindir"
  return "$rc"
}

test_push_insights_config_unset_is_silent_noop() {
  local home marker sshargs curlargs out rc curl_ran=absent
  home=$(new_home); mkdir -p "$home/.claude/pipeline"
  marker=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-invoked.XXXXXX")
  sshargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-ssh-args.XXXXXX")
  curlargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-args.XXXXXX")
  out=$(run_push_insights_case "$home" "$marker" "$sshargs" "$curlargs" 2>&1); rc=$?
  [ -e "$marker" ] && curl_ran=present
  local ssh_ran=absent; [ -e "$sshargs" ] && ssh_ran=present
  rm -rf "$home"; rm -f "$marker" "$sshargs" "$curlargs"

  assert_exit0 "$rc" "push-insights: config unset -> exit 0" || return 1
  assert_eq "$out" "" "push-insights: config unset -> silent" || return 1
  assert_eq "$curl_ran" "absent" "push-insights: config unset -> curl never invoked" || return 1
  assert_eq "$ssh_ran" "absent" "push-insights: config unset -> database never read" || return 1
}

test_push_insights_dry_run_prints_snapshot_without_posting() {
  local home marker sshargs curlargs out rc curl_ran=absent sql
  home=$(new_home); mkdir -p "$home/.claude/pipeline"
  cat > "$home/.claude/pipeline/config.local.sh" <<'EOF2'
STATUS_PUSH_URL="https://example.invalid/beat"
STATUS_PUSH_TOKEN="fake-token-value"
EOF2
  marker=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-invoked.XXXXXX")
  sshargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-ssh-args.XXXXXX")
  curlargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-args.XXXXXX")
  out=$(PI_FAKE_ITEMS='[{"id":"a1","title":"T"}]' run_push_insights_case "$home" "$marker" "$sshargs" "$curlargs" --dry-run 2>&1); rc=$?
  [ -e "$marker" ] && curl_ran=present
  sql=$(cat "$sshargs" 2>/dev/null)
  rm -rf "$home"; rm -f "$marker" "$sshargs" "$curlargs"

  assert_exit0 "$rc" "push-insights --dry-run: exit 0" || return 1
  assert_contains "$out" '"items":[{"id":"a1","title":"T"}]' "push-insights --dry-run: prints the items as the snapshot" || return 1
  assert_contains "$out" '"generated_at":"' "push-insights --dry-run: snapshot carries generated_at" || return 1
  assert_eq "$curl_ran" "absent" "push-insights --dry-run: no status-page call" || return 1
  assert_contains "$sql" "from content_items" "push-insights: reads content_items" || return 1
  assert_contains "$sql" "-p 5433 -d content_engine" "push-insights: queries the content_engine database on port 5433" || return 1
}

test_push_insights_query_is_read_only() {
  local sql
  sql=$(grep '^SQL=' "$PI_SCRIPT")
  assert_not_contains "$sql" "insert" "push-insights: query has no insert" || return 1
  assert_not_contains "$sql" "update" "push-insights: query has no update" || return 1
  assert_not_contains "$sql" "delete" "push-insights: query has no delete" || return 1
}

test_push_insights_configured_posts_derived_url_and_body() {
  local home marker sshargs curlargs out rc args
  home=$(new_home); mkdir -p "$home/.claude/pipeline"
  cat > "$home/.claude/pipeline/config.local.sh" <<'EOF2'
STATUS_PUSH_URL="https://example.invalid/beat"
STATUS_PUSH_TOKEN="fake-token-value"
EOF2
  marker=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-invoked.XXXXXX")
  sshargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-ssh-args.XXXXXX")
  curlargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-args.XXXXXX")
  out=$(PI_FAKE_ITEMS='[]' run_push_insights_case "$home" "$marker" "$sshargs" "$curlargs" 2>&1); rc=$?
  args=$(cat "$curlargs" 2>/dev/null)
  rm -rf "$home"; rm -f "$marker" "$sshargs" "$curlargs"

  assert_exit0 "$rc" "push-insights: configured, status 204 -> exit 0" || return 1
  assert_contains "$args" "https://example.invalid/insights/push" "push-insights: posts to the derived /insights/push URL" || return 1
  assert_contains "$args" "Authorization: Bearer fake-token-value" "push-insights: carries the bearer token" || return 1
}

test_push_insights_non_204_fails_loudly() {
  local home marker sshargs curlargs out rc
  home=$(new_home); mkdir -p "$home/.claude/pipeline"
  cat > "$home/.claude/pipeline/config.local.sh" <<'EOF2'
STATUS_PUSH_URL="https://example.invalid/beat"
STATUS_PUSH_TOKEN="fake-token-value"
EOF2
  marker=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-invoked.XXXXXX")
  sshargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-ssh-args.XXXXXX")
  curlargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-args.XXXXXX")
  out=$(PI_FAKE_HTTP=400 run_push_insights_case "$home" "$marker" "$sshargs" "$curlargs" 2>&1); rc=$?
  rm -rf "$home"; rm -f "$marker" "$sshargs" "$curlargs"

  assert_eq "$rc" "1" "push-insights: status page refuses -> exit 1" || return 1
  assert_contains "$out" "status page answered 400" "push-insights: names the refusal on stderr" || return 1
}

test_push_insights_ssh_failure_fails_loudly() {
  local home marker sshargs curlargs out rc curl_ran=absent
  home=$(new_home); mkdir -p "$home/.claude/pipeline"
  cat > "$home/.claude/pipeline/config.local.sh" <<'EOF2'
STATUS_PUSH_URL="https://example.invalid/beat"
STATUS_PUSH_TOKEN="fake-token-value"
EOF2
  marker=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-invoked.XXXXXX")
  sshargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-ssh-args.XXXXXX")
  curlargs=$(mktemp -u "${TMPDIR:-/tmp}/orch-curl-args.XXXXXX")
  out=$(PI_FAKE_SSH_RC=255 run_push_insights_case "$home" "$marker" "$sshargs" "$curlargs" 2>&1); rc=$?
  [ -e "$marker" ] && curl_ran=present
  rm -rf "$home"; rm -f "$marker" "$sshargs" "$curlargs"

  assert_eq "$rc" "1" "push-insights: ssh read fails -> exit 1" || return 1
  assert_eq "$curl_ran" "absent" "push-insights: ssh read fails -> nothing posted" || return 1
}

run_test test_push_insights_config_unset_is_silent_noop
run_test test_push_insights_dry_run_prints_snapshot_without_posting
run_test test_push_insights_query_is_read_only
run_test test_push_insights_configured_posts_derived_url_and_body
run_test test_push_insights_non_204_fails_loudly
run_test test_push_insights_ssh_failure_fails_loudly
