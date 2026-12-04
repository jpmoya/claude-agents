#!/bin/bash
# Shared launcher helpers (issue #8), sourced by launcher.sh and supervisor.sh right after config.sh.
# Reads $PIPE, $MAX_CONCURRENT and $MEM_FLOOR_MB at call time, so it does not source config.sh itself.
# marker_last_jq needs marker_re from hooks/pipeline-markers.sh, which both launchers also source.
pipeline_host() { hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]'; }

SETSID=$(command -v setsid >/dev/null 2>&1 && echo setsid || true)   # absent on macOS; nohup + & is enough there

# run_key <owner/repo> <issue> — prints <owner>_<repo>-<N> (#318): the one key of every per-run, queue and stage file
# (orch-<key>.*, <key>-<agent>-before.txt, locked-<key>.txt, run-<key>-<agent>.log). Same-numbered tickets of two repos
# never share a file. The issue is kept as written (leading zeros included): no arithmetic, so no octal reading.
run_key() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  printf '%s-%s\n' "${1//\//_}" "$2"
}

# Renamed repos (#792): state files and queue entries written before the rename still name the old local checkout directory
# (~/dev/scheduler, ~/dev/benjis-quoting-tool). skills/ticket-intake/repo-aliases.txt ("<old owner/repo> <new owner/repo>") is the
# one alias list; the checkout directory is named after the repo, so a missing old directory is read as its renamed sibling.
PIPELINE_REPO_ALIASES_FILE="${PIPELINE_REPO_ALIASES_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../ticket-intake/repo-aliases.txt}"

# repo_alias_new <repo name, no owner> -> the current repo name (stdout, empty when the name is not a listed old name; case-insensitive)
repo_alias_new() {
  awk -v w="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" '/^[[:space:]]*#/ { next } NF == 2 { o=$1; sub(/^.*\//, "", o); if (tolower(o) == w) { print $2; exit } }' "$PIPELINE_REPO_ALIASES_FILE" 2>/dev/null
}

# repo_dir_current <checkout path> -> the path to use: itself when it exists; else the renamed sibling directory (same parent, the old
# directory name mapped through the alias list, or the new repo name) when that exists; else the input unchanged. No network, no writes.
repo_dir_current() {
  local p="${1%/}" base new
  if [ -z "$p" ] || [ -d "$p" ]; then printf '%s\n' "$1"; return 0; fi
  base=${p##*/}; new=$(repo_alias_new "$base")
  if [ -n "$new" ] && [ -d "${p%/*}/${new##*/}" ]; then printf '%s\n' "${p%/*}/${new##*/}"; return 0; fi
  printf '%s\n' "$1"
}

# repo_slug <local checkout> — prints owner/repo from the checkout's origin (local, no network); falls back to gh. A checkout
# directory that no longer exists under its old name (#792) is read through repo_dir_current; when no sibling exists either, the old
# directory name itself is mapped through the alias list to the current owner/repo. A slug read from a live origin URL is never rewritten
# (run keys of runs already on disk are built from it).
repo_slug() {
  local u slug dir base
  dir=$1
  # the `type` guards keep a harness that extracts repo_slug alone (tests eval single functions) on the old behaviour
  ! type repo_dir_current >/dev/null 2>&1 || dir=$(repo_dir_current "$1")
  if [ -n "$1" ] && [ ! -d "$dir" ] && type repo_alias_new >/dev/null 2>&1; then   # an empty path keeps its old meaning (git -C "" = the current directory)
    base=${dir%/}; base=${base##*/}
    printf '%s' "$(repo_alias_new "$base")"; return 0
  fi
  set -- "$dir"
  u=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || u=""
  slug=$(printf '%s' "$u" | sed -E -e 's#^.*github\.com[:/]+##' -e 's#\.git$##' -e 's#/+$##')
  case "$slug" in */*) ;; *) slug="" ;; esac
  [ -n "$slug" ] || slug=$(cd "$1" 2>/dev/null && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null </dev/null) || slug=""
  printf '%s' "$slug"
}

# rk_of <local checkout> <issue> — run key of a checkout's ticket; "unknown" repo when it cannot be resolved.
rk_of() {
  local slug; slug=$(repo_slug "$1"); run_key "${slug:-unknown/unknown}" "$2"
}

# rk_pick <local checkout> <issue> — the file stem to read a run under: its run key, or (read-both fallback, #318) the
# legacy bare <N> when only a legacy set exists and its .repo names the same repo. Never returns another repo's legacy set.
rk_pick() {
  local k rf
  k=$(rk_of "$1" "$2")
  if [ ! -e "$PIPE/orch-$k.repo" ] && [ ! -e "$PIPE/orch-$k.pid" ]; then
    rf=$(cat "$PIPE/orch-$2.repo" 2>/dev/null) || rf=""
    if [ -n "$rf" ] && [ "$(repo_slug "$rf")" = "$(repo_slug "$1")" ]; then k=$2; fi
  fi
  printf '%s' "$k"
}

# migrate_legacy_runs — one-time, per run atomic rename of legacy orch-<N>.* sets to the run key (#318). A set is
# migrated only when orch-<N>.repo names a checkout whose origin resolves; a missing/unresolvable repo file leaves the
# whole set untouched. All files of the run move (orch-<N>.*, queue/orch-<N>.json, run-<N>-*.log, <N>-*-before|nags.txt)
# or none do: a destination that already exists, or a failed mv, leaves/restores the legacy names, records one error row
# (pipeline_event error: release = checkout SHA, host, route) and, once per run, goes to notify_engineering.
# TODO(next ticket): remove together with the read-both fallback.
migrate_legacy_runs() {
  local f n seen=" " repo slug key src dst pairs ok done_pairs i conflict rel
  for f in "$PIPE"/orch-[0-9]*.*; do
    [ -e "$f" ] || continue
    n=${f##*/orch-}; n=${n%%.*}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    case "$seen" in *" $n "*) continue ;; esac
    seen="$seen$n "
    repo=$(cat "$PIPE/orch-$n.repo" 2>/dev/null) || repo=""
    [ -n "$repo" ] || continue
    slug=$(repo_slug "$repo"); [ -n "$slug" ] || continue
    key=$(run_key "$slug" "$n")
    pairs=()
    for src in "$PIPE"/orch-"$n".* "$QUEUE/orch-$n.json" "$PIPE"/run-"$n"-*.log "$PIPE"/"$n"-*-before.txt "$PIPE"/"$n"-*-nags.txt; do
      [ -e "$src" ] || continue
      case "${src##*/}" in
        orch-"$n".*) dst="${src%/*}/orch-$key.${src##*/orch-$n.}" ;;
        run-"$n"-*) dst="${src%/*}/run-$key-${src##*/run-$n-}" ;;
        *) dst="${src%/*}/$key-${src##*/$n-}" ;;
      esac
      pairs+=("$src|$dst")
    done
    conflict=""
    for i in "${pairs[@]}"; do [ ! -e "${i#*|}" ] || conflict="${i#*|}"; done
    ok=1; done_pairs=()
    if [ -z "$conflict" ]; then
      for i in "${pairs[@]}"; do
        if mv "${i%%|*}" "${i#*|}" 2>/dev/null; then done_pairs+=("$i"); else ok=0; break; fi
      done
      if [ "$ok" = 0 ]; then for i in ${done_pairs[@]+"${done_pairs[@]}"}; do mv "${i#*|}" "${i%%|*}" 2>/dev/null; done; fi
    else ok=0; fi
    if [ "$ok" = 1 ]; then
      command -v slog >/dev/null 2>&1 && slog "[migrate] orch-$n.* -> orch-$key.* (${#pairs[@]} files)"
      continue
    fi
    # one error row and one alert per run key until it is resolved
    [ -e "$PIPE/migrate-error-$key" ] && continue
    : > "$PIPE/migrate-error-$key" 2>/dev/null || true
    rel=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse HEAD 2>/dev/null || echo unknown)
    pipeline_event error --arg level error --arg route supervisor/migrate-run-key --arg release "$rel" \
      --arg msg "legacy run set orch-$n.* could not be renamed to orch-$key.*; left untouched" --argjson issue "$n"
    command -v slog >/dev/null 2>&1 && slog "[migrate] error: legacy orch-$n.* not renamed to $key (release=$rel)"
    command -v notify_engineering >/dev/null 2>&1 \
      && notify_engineering "$n" ":warning:" "Run-key migration failed; legacy files left untouched (release $rel)" "$slug" || true
  done
}

count_running() {  # [own run key] — a launcher's own pid reservation (#451) is not a running slot
  local n=0
  # intake runs (#114) and PM spec runs (#115) count against MAX_CONCURRENT too. Spec runs were left out while a live one
  # kept the tick lock and so stopped every later tick; since ticks run beside it (#182) they need their slot counted, or
  # each tick could start one more. Goal pids (goal-*.pid) are coordinators and stay out.
  for f in "$PIPE"/orch-*.pid "$PIPE"/intake-*.pid "$PIPE"/spec-*.pid; do
    [ -e "$f" ] || continue
    [ -n "${1:-}" ] && [ "$f" = "$PIPE/orch-$1.pid" ] && continue
    kill -0 "$(cat "$f")" 2>/dev/null && n=$((n + 1))
  done
  echo "$n"
}

mem_available_mb() {
  if [ -r /proc/meminfo ]; then awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo
  else vm_stat 2>/dev/null | awk '/page size of/ {ps=$8} /Pages free|Pages inactive|Pages speculative/ {gsub(/\./,"",$NF); p+=$NF} END {print int(p*ps/1048576)}'
  fi
}

has_capacity() {  # [own run key]
  [ "$(count_running "${1:-}")" -lt "$MAX_CONCURRENT" ] && [ "$(mem_available_mb)" -ge "$MEM_FLOOR_MB" ]
}

marker_last_jq() {  # prints (no gh call) the jq expression yielding the newest real routing marker first line, or "none"; NOTEs and off-vocabulary lines are inert
  # #700: a `**[jp] SKIP MOCKUPS**` comment counts whenever its first line is exactly that string — any author, any
  # channel (Slack relay, direct GitHub comment, in-session post), no `JP said:` quote required. No per-source trust
  # distinction (dropped the #272 issue-author + quote check). #620: a relayed `**[jp] MOCKUPS APPROVED**` / `**[jp] GO**`
  # is unchanged by #700 and still counts only from the issue author when known (the orchestrator's jp_go re-checks it).
  # #701: the mockup gate is skip-by-default now. A `**[jp] REVIEW MOCKUPS**` comment (same any-author/any-channel
  # validity test as SKIP MOCKUPS — it is a flag read from raw comments, never added to `markers_for jp`/`marker_re`,
  # so it can never read as an approval or displace the gate as a routing marker itself) opts this ticket back into the
  # old terminal gate. An explicit `**[jp] SKIP MOCKUPS**` still wins over a standing REVIEW MOCKUPS.
  local skip='def lg: ((.author | objects | .login) // (.user | objects | .login)); ((lg // (.comments[0] | lg)) // null) as $ia | '
  skip="$skip"'([.comments[] | select((.body | type) == "string") | (.body | split("\n")[0] | rtrimstr("\r"))] | any(test("^\\*\\*\\[jp\\] REVIEW MOCKUPS\\*\\*[[:space:]]*$"))) as $review | '
  skip="$skip"'[.comments[] | select((.body | type) == "string") | select((.body | split("\n")) as $l | if ($l[0] | rtrimstr("\r") | test("^\\*\\*\\[jp\\] SKIP MOCKUPS\\*\\*[[:space:]]*$")) then true elif ($l[0] | rtrimstr("\r") | test("^\\*\\*\\[jp\\] (MOCKUPS APPROVED|GO)\\*\\*[[:space:]]*$")) then (($ia == null) or (lg == $ia)) else true end)'
  # a valid skip posted anywhere (even before the gate comment) supersedes a newest MOCKUPS PENDING APPROVAL; so does
  # the new default (#701) when no REVIEW MOCKUPS flag was raised
  printf '%s | .body | split("\\n")[0] | select(test(%s))] | if ((last // "") | contains("] MOCKUPS PENDING APPROVAL")) and ((map(select(rtrimstr("\\r") | test("^\\\\*\\\\*\\\\[jp\\\\] SKIP MOCKUPS\\\\*\\\\*[[:space:]]*$"))) | length > 0) or ($review | not)) then . + ["**[jp] SKIP MOCKUPS**"] else . end | last // "none"' "$skip" "$(marker_re | jq -Rs .)"
}

marker_name_from_line() {  # <first line of a routing-marker comment | none> -> bare marker name ("TESTS APPROVED"), empty for none
  case "$1" in
    none|"") return 0 ;;
    *) printf '%s' "$1" | sed -e 's/^\*\*\[[^]]*\] //' -e 's/\*\*.*$//' -e 's/:.*$//' -e 's/[[:space:]]*$//' ;;
  esac
}

# write_title_marker <repo dir> <issue> <rm-title-on-fail 0|1> [<run_key>] — ONE gh call (--json title,comments) refreshes
# orch-<key>.title and orch-<key>.marker (key = run_key of the checkout's repo + issue). A failed fetch removes the marker (never stale); the title only when asked.
write_title_marker() {
  local repo=$1 issue=$2 rmtitle=${3:-0} rk=${4:-} info title line marker
  [ -n "$rk" ] || rk=$(rk_of "$repo" "$issue")
  info=$(cd "$repo" && gh issue view "$issue" --json title,author,comments 2>/dev/null </dev/null) || info=""
  title=$(printf '%s' "$info" | jq -r '.title // empty' 2>/dev/null) || title=""
  if [ -n "$title" ]; then printf '%s\n' "$title" > "$PIPE/orch-$rk.title"
  elif [ "$rmtitle" = 1 ]; then rm -f "$PIPE/orch-$rk.title"; fi
  marker=""
  if [ -n "$info" ]; then
    line=$(printf '%s' "$info" | jq -r "$(marker_last_jq)" 2>/dev/null) || {
      line=""; type slog >/dev/null 2>&1 && slog "[marker-parse] #$issue — jq failed reading markers; release=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --short HEAD 2>/dev/null || echo unknown) environment=$(hostname -s 2>/dev/null || echo unknown) route=pipeline-lib/write_title_marker"; }
    marker=$(marker_name_from_line "$line")
  fi
  if [ -n "$marker" ]; then printf '%s\n' "$marker" > "$PIPE/orch-$rk.marker"; else rm -f "$PIPE/orch-$rk.marker"; fi
}

# limit_kind_of <file> — looks at the last 20 lines, case-insensitive: a `hit your … limit` line prints monthly_spend
# (contains "spend limit"), weekly (contains "weekly limit") or other; no match prints nothing.
limit_kind_of() {
  local line
  line=$(tail -n 20 "$1" 2>/dev/null | grep -iE 'hit your.*limit' | tail -1) || true
  [ -n "$line" ] || return 0
  case $(printf '%s' "$line" | tr '[:upper:]' '[:lower:]') in
    *"spend limit"*) echo monthly_spend ;;
    *"weekly limit"*) echo weekly ;;
    *) echo other ;;
  esac
}

# last_launch_segment <log> — prints everything after the last `===== … LAUNCH … =====` header of a run/goal log (the whole
# file when there is no header); nothing when the log is missing.
last_launch_segment() {
  [ -f "$1" ] || return 0
  awk '/^===== .* LAUNCH .* =====$/ {buf=""; next} {buf = buf $0 "\n"} END {printf "%s", buf}' "$1" 2>/dev/null
}

# last_launch_segment_line <log> — the last non-empty line of that segment. Used to classify an exit.
last_launch_segment_line() {
  [ -f "$1" ] || return 0
  last_launch_segment "$1" | awk 'NF {l=$0} END {print l}' 2>/dev/null
}

# redact / sentry_report — shared by infra/ci-runners/ci-queue-collect.sh (#643) and agents_down_error below (#837).
redact() {  # stdin -> stdout, with GH_TOKEN / SLACK_WEBHOOK_URL values stripped
  local s; s=$(cat)
  [ -z "${GH_TOKEN:-}" ] || s=${s//"$GH_TOKEN"/***}
  [ -z "${SLACK_WEBHOOK_URL:-}" ] || s=${s//"$SLACK_WEBHOOK_URL"/***}
  printf '%s' "$s"
}

# sentry_report <message> [route] [release] [environment] — one error event to SENTRY_DSN; silent no-op without a valid DSN.
# The optional arguments default to $SENTRY_ROUTE, $RELEASE and $ENVIRONMENT. Never fails the caller.
sentry_report() {
  local dsn=${SENTRY_DSN:-} body id msg route=${2:-${SENTRY_ROUTE:-pipeline}} rel=${3:-${RELEASE:-unknown}} env=${4:-${ENVIRONMENT:-unknown}}
  [[ $dsn =~ ^(https?)://([^@:/]+)@([^/]+)/([0-9]+)/?$ ]] || return 0
  local proto=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]} hostpart=${BASH_REMATCH[3]} project=${BASH_REMATCH[4]}
  msg=$(printf '%s' "$1" | redact)
  id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  body=$(jq -cn --arg m "$msg" --arg r "$rel" --arg e "$env" --arg route "$route" --arg id "$id" \
    '{event_id:$id,message:$m,level:"error",platform:"other",release:$r,environment:$e,tags:{route:$route}}')
  curl -sS --max-time 10 -o /dev/null -X POST "$proto://$hostpart/api/$project/store/" \
    -H "X-Sentry-Auth: Sentry sentry_version=7, sentry_key=$key, sentry_client=claude-agents-pipeline/1" \
    -H "Content-Type: application/json" --data "$body" >/dev/null 2>&1 </dev/null || true
}

# ---- agents down (#837): this host cannot run agents --------------------------------------------------------------------
# Incident 2026-11-25: the VM's Claude session expired and every launch failed for ~38 h with nothing saying why.
# One host-level state file, $PIPE/agents-down.state:
#     down <since epoch> <cause: auth|weekly|monthly_spend> <last probe epoch>
#     ok <cleared epoch>
# Raised by `claude auth status` reporting logged out (agents_down_check, every supervisor tick) or by a failed run whose last
# launch segment shows an auth failure or a weekly / monthly spend limit (agents_down_exit, orchestrator, lead, intake, spec).
# Cleared by a successful run, or by a successful probe run (only while the alert stands, at most every AGENTS_DOWN_PROBE_SECS).
# A log last written before the clear never raises it again. Shown by `launcher.sh status`, posted to Slack once per outage and
# published to the status page (build-runs-json.py goalstall). Only fixed phrases leave this code: never CLI output (it carries
# the account's email and org) and never log text.
_ad_on() { [ "${AGENTS_DOWN_CHECK_ENABLED:-1}" = 1 ] && [ -n "${PIPE:-}" ]; }
_ad_log() { if type slog >/dev/null 2>&1; then slog "$*"; else echo "$*" >&2; fi; }
_ad_mtime() { python3 -c 'import os,sys; print(int(os.path.getmtime(sys.argv[1])))' "$1" 2>/dev/null; }

# agents_down_kind_of <file> — auth (a line STARTING with one of the CLI's two auth failures) | weekly | monthly_spend | nothing.
# Short ("other") limits never count.
agents_down_kind_of() {
  local lk
  if grep -qE '^(Failed to authenticate|Not logged in)' "$1" 2>/dev/null; then echo auth; return 0; fi
  lk=$(limit_kind_of "$1")
  case "$lk" in weekly|monthly_spend) echo "$lk" ;; esac
}

agents_down_reason() {  # <cause> — the same phrases as build-runs-json.py _AGENTS_DOWN
  case "$1" in
    weekly) echo "Claude weekly usage limit reached" ;;
    monthly_spend) echo "Claude monthly spend limit reached" ;;
    *) echo "Claude is logged out or its sign-in failed" ;;
  esac
}
agents_down_action() {  # <cause> — the Mac signs in with a token file (headless runs cannot read its keychain), the VM with a login
  case "$1" in
    weekly|monthly_spend) echo "Wait for the reset or raise the limit" ;;
    *) if [ "$(uname -s)" = Darwin ]; then echo "Renew the token on that Mac: run claude setup-token, then save it to ~/.claude/pipeline/oauth-token"
       else echo "Log in on that host: claude auth login"; fi ;;
  esac
}

# _ad_read — sets AD_STATE (down|ok|""), AD_SINCE, AD_CAUSE, AD_PROBE, AD_CLEARED from the state file
_ad_read() {
  local a="" b="" c="" d=""
  AD_STATE=""; AD_SINCE=0; AD_CAUSE=auth; AD_PROBE=0; AD_CLEARED=0
  [ -f "$PIPE/agents-down.state" ] && read -r a b c d < "$PIPE/agents-down.state" 2>/dev/null
  case "$b" in ''|*[!0-9]*) return 0 ;; esac
  case "$a" in
    down) AD_STATE=down; AD_SINCE=$b; AD_CAUSE=${c:-auth}; case "$d" in ''|*[!0-9]*) ;; *) AD_PROBE=$d ;; esac ;;
    ok) AD_STATE=ok; AD_CLEARED=$b ;;
  esac
}

# agents_down_error <fixed message> — a failure of this mechanism itself: log line + Sentry (release = commit SHA, environment, route)
agents_down_error() {
  local rel env; rel=$(git -C "$_CLAIM_LIB_DIR" rev-parse HEAD 2>/dev/null || echo unknown); env=$(pipeline_host)
  _ad_log "[agents-down] error: $1 release=$rel environment=$env route=supervisor/agents-down"
  [ -n "${SENTRY_DSN:-}" ] || _ad_log "[agents-down] SENTRY_DSN unset: the error above is logged only"
  sentry_report "agents-down: $1" supervisor/agents-down "$rel" "$env"
}

_ad_write() {  # <state line> — temp + mv, so readers never see a half-written file
  local f="$PIPE/agents-down.state"
  if [ ! -d "$f" ] && mkdir -p "$PIPE" 2>/dev/null && { printf '%s\n' "$1" > "$f.$$"; } 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null; then return 0; fi
  rm -f "$f.$$" 2>/dev/null
  agents_down_error "state write failed"
  return 1
}

agents_down_raise() {  # <cause> — no-op while the alert already stands (since, cause and the one Slack post are per outage)
  local host
  _ad_read
  [ "$AD_STATE" != down ] || return 0
  _ad_write "down $(date +%s) $1 0" || return 0
  host=$(pipeline_host)
  _ad_log "[agents-down] $host cannot run agents: $(agents_down_reason "$1")"
  type _cs_slack >/dev/null 2>&1 || . "$_CLAIM_LIB_DIR/code-sync.sh"
  _cs_slack "$host cannot run agents: $(agents_down_reason "$1"). $(agents_down_action "$1"). release=$(git -C "$_CLAIM_LIB_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown) environment=$host route=supervisor/agents-down"
}

agents_down_clear() {  # <what proved the host works again>
  _ad_read
  [ "$AD_STATE" = down ] || return 0
  _ad_write "ok $(date +%s)" || return 0
  _ad_log "[agents-down] cleared by a successful $1"
}

# agents_down_exit <log> <exit file> — one exit of a launched run (orchestrator, lead, intake, spec). A failed run (non-zero or
# no exit code) may raise; a successful one may clear. Safe to call again for the same exit: a log last written before the clear
# raises nothing, and an exit older than the alert clears nothing.
agents_down_exit() {
  local log=$1 exf=$2 code="" seg kind lk at
  _ad_on || return 0
  [ -f "$exf" ] && code=$(tr -dc '0-9' < "$exf" 2>/dev/null)
  seg=$(mktemp "${TMPDIR:-/tmp}/agents-down.XXXXXX" 2>/dev/null) || return 0
  last_launch_segment "$log" > "$seg"
  _ad_read
  if [ "$code" = 0 ]; then
    lk=$(limit_kind_of "$seg"); at=$(_ad_mtime "$exf")
    [ -z "$lk" ] && [ "$AD_STATE" = down ] && [ "${at:-0}" -gt "$AD_SINCE" ] && agents_down_clear run
  else
    kind=$(agents_down_kind_of "$seg"); at=$(_ad_mtime "$log")
    [ -n "$kind" ] && [ "${at:-0}" -gt "$AD_CLEARED" ] && agents_down_raise "$kind"
  fi
  rm -f "$seg"
  return 0
}

# _ad_bounded <secs> <cmd...> — the command's output (stdout + stderr), its exit code, or 124 when it ran past <secs> (its whole
# process group is killed). python3: macOS ships no `timeout`.
_ad_bounded() {
  python3 -c '
import os, signal, subprocess, sys
try:
    p = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
except OSError:
    sys.exit(127)
try:
    out = p.communicate(timeout=float(sys.argv[1]))[0]
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    p.communicate()
    sys.exit(124)
sys.stdout.buffer.write(out)
sys.exit(p.returncode if p.returncode >= 0 else 128 - p.returncode)
' "$@" 9>&-
}

# agents_down_check — once per supervisor tick, in the environment launches use. `claude auth status` (free) exiting 1 with
# "loggedIn": false raises; any other answer (logged in, unreadable, unsupported, hung) raises and clears nothing, because it can
# report logged in while the session cannot be refreshed. While the alert stands: one minimal probe run per AGENTS_DOWN_PROBE_SECS.
# Healthy host: no probe. Returns 0 always.
agents_down_check() {
  local out rc now kind tmp
  _ad_on || return 0
  # first check on this host (no state yet): stamp it `ok` now, so failed logs left from before the deploy (a parked goal keeps its
  # own and is re-read every tick) never raise a banner for an outage that is over. A host still logged out is caught just below.
  [ -e "$PIPE/agents-down.state" ] || _ad_write "ok $(date +%s)"
  command -v claude >/dev/null 2>&1 || return 0
  out=$(_ad_bounded "${AGENTS_DOWN_STATUS_TIMEOUT_SECS:-30}" claude auth status); rc=$?
  [ "$rc" = 1 ] && [ "$(printf '%s' "$out" | jq -r '.loggedIn' 2>/dev/null)" = false ] && agents_down_raise auth
  _ad_read
  [ "$AD_STATE" = down ] || return 0
  now=$(date +%s)
  [ $((now - AD_PROBE)) -ge "${AGENTS_DOWN_PROBE_SECS:-900}" ] || return 0
  _ad_write "down $AD_SINCE $AD_CAUSE $now" || return 0   # recorded before the run: a tick stopped mid-probe still waits
  out=$(cd "${TMPDIR:-/tmp}" && _ad_bounded "${AGENTS_DOWN_PROBE_TIMEOUT_SECS:-90}" env -u PIPELINE_ISSUE -u PIPELINE_AGENT -u PIPELINE_REPO \
    claude --model "${AGENTS_DOWN_PROBE_MODEL:-haiku}" --setting-sources "" --strict-mcp-config --tools "" --no-session-persistence -p "Reply with OK."); rc=$?
  if [ "$rc" = 0 ]; then agents_down_clear probe; return 0; fi
  if [ "$rc" = 124 ]; then agents_down_error "probe timed out"; return 0; fi
  # the newest evidence names the cause (a re-login that then hits a spend limit changes the action shown)
  tmp=$(mktemp "${TMPDIR:-/tmp}/agents-down.XXXXXX" 2>/dev/null) || tmp=""
  if [ -n "$tmp" ]; then
    printf '%s\n' "$out" > "$tmp"; kind=$(agents_down_kind_of "$tmp"); rm -f "$tmp"
    [ -z "$kind" ] || [ "$kind" = "$AD_CAUSE" ] || _ad_write "down $AD_SINCE $kind $now"
  fi
  agents_down_error "probe failed (exit $rc)"
  return 0
}

# agents_down_line — one line for `launcher.sh status` while the alert stands, nothing otherwise
agents_down_line() {
  [ -n "${PIPE:-}" ] || return 0
  _ad_read
  [ "$AD_STATE" = down ] || return 0
  printf '!! AGENTS DOWN: %s cannot run agents since %s: %s. %s\n' "$(pipeline_host)" \
    "$(python3 -c "import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), tz=datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))" "$AD_SINCE" 2>/dev/null)" \
    "$(agents_down_reason "$AD_CAUSE")" "$(agents_down_action "$AD_CAUSE")"
}

# pipeline_event <event> [jq --arg/--argjson pairs…] — appends one row (v, ts, host, event + the given fields) to
# $LOGDIR/events.jsonl. Any failure is swallowed: logging never blocks a launch or a supervisor tick.
pipeline_event() {
  local ev=${1:-}; shift 2>/dev/null || true
  local dir=${LOGDIR:-$HOME/logs/pipeline} row
  row=$(jq -nc --arg event "$ev" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg host "$(pipeline_host)" "$@" \
    '{v:1,ts:$ts,host:$host,event:$event} + ($ARGS.named | del(.event,.ts,.host))' 2>/dev/null) || return 0
  { mkdir -p "$dir" && printf '%s\n' "$row" >> "$dir/events.jsonl"; } 2>/dev/null || true
  return 0
}

# log_run_launch <owner/repo> <issue> <reason> <restart_n> <queue_wait_s|""> [<run_key>] — writes $PIPE/orch-<run_key>.run-id, clears
# .exit-logged and appends the run_launch row. Call right after the process is started.
log_run_launch() {
  local repo=$1 issue=$2 reason=$3 restart_n=${4:-0} qw=${5:-} rk=${6:-} run_id
  [ -n "$rk" ] || rk=$(run_key "${repo:-unknown/unknown}" "$issue")
  run_id="$(pipeline_host)-orch-$issue-$(date +%s)"
  rm -f "$PIPE/orch-$rk.exit-logged" 2>/dev/null
  printf '%s\n' "$run_id" > "$PIPE/orch-$rk.run-id" 2>/dev/null || true
  case "$qw" in ''|*[!0-9]*) qw=null ;; esac
  case "$issue" in ''|*[!0-9]*) return 0 ;; esac
  pipeline_event run_launch --arg run_id "$run_id" --arg repo "$repo" --argjson issue "$issue" --arg reason "$reason" \
    --argjson restart_n "${restart_n:-0}" --argjson queue_wait_s "$qw"
  return 0
}

# Issue #451 — pid reservation: a launcher writes its own pid to orch-<key>.pid right after the liveness check, so the
# claim-settle wait is covered by the same guard a running orchestrator uses. pid_reserve_restore puts the earlier content
# back (or removes the file) only while the file still holds our pid, so a loser never clobbers the winner's reservation.
PID_RES_PREV=""; PID_RES_HAD=0; PID_RES_ACTIVE=0; PID_RES_TRAP=0
pid_reserve() {  # <run key> — call only after the liveness check passed
  local f="$PIPE/orch-$1.pid"
  if [ -f "$f" ]; then PID_RES_HAD=1; PID_RES_PREV=$(cat "$f" 2>/dev/null || true); else PID_RES_HAD=0; PID_RES_PREV=""; fi
  echo "$$" > "$f"; PID_RES_ACTIVE=1
}
pid_reserve_trap() {  # <run key> <exit code> — an EXIT trap does not run on an unhandled INT/TERM/HUP: restore, then exit
  trap "pid_reserve_restore '$1'; exit $2" INT TERM HUP; PID_RES_TRAP=1
}
pid_reserve_held() {  # <run key> — true while the pid file still holds our pid
  [ "$(cat "$PIPE/orch-$1.pid" 2>/dev/null)" = "$$" ]
}
pid_reserve_done() {  # the reservation ended (spawned, or handed over): drop the signal trap, nothing left to restore
  PID_RES_ACTIVE=0
  [ "$PID_RES_TRAP" = 1 ] && { trap - INT TERM HUP; PID_RES_TRAP=0; }
  return 0
}
pid_reserve_restore() {  # <run key> — undo a reservation that did not end in a spawn
  [ "$PID_RES_ACTIVE" = 1 ] || return 0
  pid_reserve_done
  pid_reserve_held "$1" || return 0
  if [ "$PID_RES_HAD" = 1 ]; then printf '%s\n' "$PID_RES_PREV" > "$PIPE/orch-$1.pid"; else rm -f "$PIPE/orch-$1.pid"; fi
}
# launch_skip <issue> <route orchestrate|supervisor> — a lost pid verify: events row (reason pid-held; release, environment,
# route tags) plus the existing Slack webhook. Issue number only. Never fails the caller.
launch_skip() {
  pipeline_event launch_skip --argjson issue "${1:-0}" --arg reason pid-held \
    --arg release "$(git -C "$_CLAIM_LIB_DIR" rev-parse HEAD 2>/dev/null || echo unknown)" \
    --arg environment "$(pipeline_host)" --arg route "$2"
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"launch skipped (#${1:-0}, reason pid-held, host $(hostname -s), route $2, release $(git -C "$_CLAIM_LIB_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown))\"}" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}

# claim_winner <local_path> <issue> — prints the host of the earliest "**[supervisor] NOTE** claim: <host> <ts>" comment
# inside CLAIM_WINDOW_SECS (empty if none). Shared by dispatch and hand launch (#217). A failed comment read returns 1,
# prints nothing and records a claim_lookup_failed event (issue number only), so callers fail closed.
# claim_alert <issue> <stage> — best-effort Slack alert (existing SLACK_WEBHOOK_URL) for a claim-lookup failure. Host and
# issue number only; silent when no webhook is configured. Never fails the caller.
claim_alert() {
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"claim lookup failed (#${1:-0}, stage $2, host $(hostname -s), route claim-arbitration, release $(git -C "$_CLAIM_LIB_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)); launch refused\"}" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}

# classify_migration_alert <reason> — classify-migration-sql.sh (#820) could not do its job (unreadable file, crash): the caller fails
# closed to BLOCKED needs_jp. Records a classify_migration_failed event (release = commit SHA, environment, route tags; the reason is
# one of two fixed phrases, never SQL or a path) and posts to the existing SLACK_WEBHOOK_URL. Never fails the caller.
classify_migration_alert() {
  local rel; rel=$(git -C "$_CLAIM_LIB_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
  pipeline_event classify_migration_failed --arg reason "${1:-unknown}" --arg release "$rel" \
    --arg environment "$(pipeline_host)" --arg route classify-migration
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"classify-migration-sql.sh failed (${1:-unknown}, host $(hostname -s), route classify-migration, release ${rel:0:7}); the deployer falls back to BLOCKED needs_jp\"}" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}

# launch_alert <goal id> <issue> [route] [outcome] — best-effort Slack alert (existing SLACK_WEBHOOK_URL) when deliver.sh could not
# launch a goal (route deliver-register, outcome "closed as stopped"; resume --now passes its own). Goal id, issue number, host, route and
# release (commit SHA) only: no instruction text. Never fails the caller.
launch_alert() {
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"deliver.sh: launch failed for goal ${1:-?} (issue #${2:-0}, host $(hostname -s), route ${3:-deliver-register}, release $(git -C "$_CLAIM_LIB_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)); ${4:-closed as stopped}\"}" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}

# cleanup_finished_worktree <local_repo_path> <issue> — removes THIS host's copy of a finished ticket's worktree, if
# any. Called at every terminal transition (issue closed, or a DEPLOYED/SPLIT/REJECTED marker), on every host, so a
# ticket built on one machine and merged by a deployer on the other still gets its leftover copy cleared (the deployer's
# own pre-merge removal in deployer.md only ever reaches the worktree on the host that runs the merge). Matches by the
# `issue-<N>-*` / `issue-<N>` directory convention under <repo>/.worktrees/ — never touches a reviewer/scratch worktree
# (those are the creating agent's own responsibility) or anything outside .worktrees/. Best-effort: logs and continues
# on failure (e.g. a background process still writing inside it) rather than blocking the caller's done/held bookkeeping.
cleanup_finished_worktree() {
  type slog >/dev/null 2>&1 || slog() { echo "$*" >&2; }
  local repo="$1" issue="$2" wt
  [ -n "$repo" ] && [ -n "$issue" ] && [ -d "$repo/.worktrees" ] || return 0
  for wt in "$repo"/.worktrees/issue-"$issue"-* "$repo"/.worktrees/issue-"$issue"; do
    [ -e "$wt" ] || continue
    if git -C "$repo" worktree remove --force "$wt" 2>>"$SLOG"; then
      slog "[worktree-cleanup] #$issue — removed $wt"
    else
      slog "[worktree-cleanup] #$issue — remove failed for $wt (left in place; will retry next terminal check)"
    fi
  done
  git -C "$repo" worktree prune 2>/dev/null || true
}

# _remote_owner_repo <local_path> — best-effort "owner/repo" from that checkout's `origin` remote URL (ssh or https),
# not the DISPATCH_REPOS config slug, so a renamed/re-pointed remote is still resolved correctly. Empty on any failure.
_remote_owner_repo() {
  local url=$1
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || { printf ''; return 1; }
  case "$url" in
    git@github.com:*) url="${url#git@github.com:}" ;;
    ssh://git@github.com/*) url="${url#ssh://git@github.com/}" ;;
    https://github.com/*) url="${url#https://github.com/}" ;;
    *) printf ''; return 1 ;;
  esac
  url="${url%.git}"
  case "$url" in */*) printf '%s' "$url" ;; *) return 1 ;; esac
}

# integration_branch_for <repo name, no owner> -> the branch PRs land on: staging for the ops tool and the sales tool, else main.
# scheduler and benjis-quoting-tool are the pre-rename names (benjis-ops-tool, benjis-sales-tool; #109, #792); all four are kept so
# a host whose DISPATCH_REPOS/cache has not re-resolved yet still maps correctly, and canonicalize_repo_lists's rewrite to
# benjis-ops-tool keeps the staging branch (it fell through to main before #792).
integration_branch_for() {
  case "$1" in
    scheduler|benjis-ops-tool|benjis-quoting-tool|benjis-sales-tool) echo staging ;;
    *) echo main ;;
  esac
}

# _issue_num_from <string> — the digits of an `issue-<N>` segment in <string>, matching `issue-<N>`, `issue-<N>-*`,
# and a prefixed form `<anything>/issue-<N>[-*]` (so a branch like `fix/issue-492-retry` resolves too, not only a
# bare `issue-492-retry`). Empty when no such segment is present, or when the captured run of characters up to the
# next `-` is not purely digits (e.g. `issue-492b-x` resolves to nothing, not the wrong number).
_issue_num_from() {
  local s=${1:-} seg n
  case "$s" in
    */issue-*) seg="${s##*/issue-}" ;;
    issue-*) seg="${s#issue-}" ;;
    *) return 0 ;;
  esac
  n="${seg%%-*}"
  case "$n" in ''|*[!0-9]*) ;; *) printf '%s' "$n" ;; esac
}

# sweep_stale_worktrees — cleanup_finished_worktree only removes issue-<N>-* worktrees on ticket-terminal events, so ad hoc
# ones (release/promo/review) never get cleaned automatically; this sweeps DISPATCH_REPOS' .worktrees/ for any worktree whose
# branch is merged into its integration branch and has no real uncommitted work, removing it (or just logging, under
# WORKTREE_SWEEP_DRY_RUN=1). "Merged" is either a squash/rebase/merge PR found via `gh pr list --head` (asks GitHub
# directly, so it recognises a squash merge, which leaves no shared ancestry with the integration branch) OR the branch
# being merge-base --is-ancestor of the integration branch (direct-push / fast-forward, no PR). Logs every decision via
# slog, same as cleanup_finished_worktree.
#
# #492 issue-open guard: on top of the merge check above, a worktree/branch that maps to a GitHub issue number is
# never removed while that issue is still OPEN — even when its PR has merged (e.g. a ticket back in a
# fix cycle after its PR merged, must survive a sweep). The number is resolved from EITHER the worktree
# directory's own name (the `issue-<N>-*` / `issue-<N>` convention cleanup_finished_worktree also matches on) OR
# the branch name (which may differ from the directory — deployer.md: "directories are issue-N-slug, branches may
# differ" — and may itself carry a prefix, e.g. `fix/issue-492-retry`), via _issue_num_from. Checking both, not
# just one, means a naming mismatch can only ever cause an EXTRA (harmless) gh lookup, never a missed guard. A
# worktree/branch that maps to no issue number at all (release/promo/review/etc.) is unaffected: the merge/
# ancestor check alone still governs it, exactly as before. The issue's state must come back an explicit
# CLOSED/MERGED to proceed; OPEN skips, and anything else at all — a `gh` failure, empty output, "null", an
# unrecognised state string — fails closed (never removed), same defensive stance as the rest of this function.
# Repeated fail-closed skips in the same tick (more than one) post a single throttled Slack alert via
# worktree_sweep_alert, so a rate-limit blip on one worktree does not page anyone but a real pattern still
# surfaces. Every decision below is tagged release=<HEAD sha> environment=<host> route=worktree-sweep, same
# substitute-for-Sentry observability pattern as the rest of skills/orchestrate/*.sh (migrate_legacy_runs above).
_sweep_over_budget() { [ -n "${WORKTREE_SWEEP_DEADLINE:-}" ] && [ "$(date +%s)" -ge "$WORKTREE_SWEEP_DEADLINE" ]; }
sweep_stale_worktrees() {
  type slog >/dev/null 2>&1 || slog() { echo "$*" >&2; }
  [ "${#DISPATCH_REPOS[@]}" -gt 0 ] || return 0   # bash 3.2 (macOS) + `set -u` errors on an empty array's "${arr[@]}"
  local entry owner_repo repo_name local_path integration_branch path branch detached wt_line remote_repo
  local wt st line p first_bad ok tip fp_history pr_json merged_via_pr
  local issue_num issue_state rel tags skip_word fail_closed_count=0
  rel=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse HEAD 2>/dev/null || echo unknown)
  tags="release=$rel environment=$(pipeline_host) route=worktree-sweep"
  for entry in "${DISPATCH_REPOS[@]}"; do
    owner_repo="${entry%%:*}"; local_path="${entry#*:}"; local_path="${local_path/#\~/$HOME}"
    [ -d "$local_path/.git" ] || continue
    repo_name="${owner_repo##*/}"
    integration_branch=$(integration_branch_for "$repo_name")
    # owner/repo for `gh pr list --repo` — from the checkout's own remote, not the (possibly stale) config slug.
    # Falls back to the config slug when the remote URL can't be parsed (gh pr lookup then falls back too, below).
    remote_repo=$(_remote_owner_repo "$local_path") || remote_repo="$owner_repo"
    # The integration branch's own first-parent history (read once per repo): a worktree branch whose tip is ON
    # this line has no commits of its own — either just cut from it, or already fast-forwarded in — and must
    # never be swept. A read failure fails closed (never sweep this repo this tick).
    fp_history=$(git -C "$local_path" rev-list --first-parent "origin/$integration_branch" 2>/dev/null) || fp_history=""
    if [ -z "$fp_history" ]; then
      slog "[worktree-sweep] skipped $owner_repo: cannot read origin/$integration_branch history ($tags)"
      continue
    fi
    path=""; branch=""; detached=0
    while IFS= read -r wt_line || [ -n "$wt_line" ]; do
      case "$wt_line" in
        "worktree "*) path="${wt_line#worktree }"; branch=""; detached=0 ;;
        "branch "*) branch="${wt_line#branch }"; branch="${branch#refs/heads/}" ;;
        "detached") detached=1 ;;
        "")
          # blank line = end of this worktree's record; process it, then reset for the next one
          case "$path" in
            "$local_path/.worktrees/"*) ;;
            *) path=""; continue ;;   # the main worktree itself (repo root) — never swept
          esac
          wt="$path"; path=""
          # #796: the sweep runs as a bounded background job; past WORKTREE_SWEEP_DEADLINE (epoch, set by the caller) it stops
          # and leaves the rest to the next pass. Unset = no limit (a direct call, the tests).
          if _sweep_over_budget; then slog "[worktree-sweep] time budget reached; the remaining worktrees are swept on the next pass ($tags)"; break 2; fi
          skip_word="skipped"; [ "${WORKTREE_SWEEP_DRY_RUN:-0}" = 1 ] && skip_word="would-skip"
          if [ "$detached" = 1 ]; then
            slog "[worktree-sweep] skipped $wt: detached HEAD (review/scratch, not swept) ($tags)"
            continue
          fi
          [ -n "$branch" ] || continue
          # Merged? First ask GitHub directly: a merged PR for this head branch is a real signal that recognises
          # squash and rebase merges (which share no ancestry with the integration branch, so merge-base
          # --is-ancestor can never see them — confirmed 0/124 matches on real DISPATCH_REPOS worktrees before this
          # fix, since this org merges by squash). On a `gh` error (network/rate-limit/auth), fall back to the
          # ancestor check alone rather than erroring the whole sweep.
          merged_via_pr=0
          if pr_json=$(gh pr list --head "$branch" --state merged --json number,mergedAt --repo "$remote_repo" 2>/dev/null); then
            case "$pr_json" in
              ''|'[]') ;;   # no merged PR on GitHub for this head branch
              *) merged_via_pr=1 ;;
            esac
          else
            slog "[worktree-sweep] gh pr lookup failed for $wt ($branch, $remote_repo); falling back to ancestor check only ($tags)"
          fi
          if [ "$merged_via_pr" = 1 ]; then
            : # confirmed merged via a GitHub PR (squash/rebase/merge) — a real signal, the fresh/ff guard below is
              # specifically about merge-base's false positives and does not apply here
          else
            if ! git -C "$local_path" merge-base --is-ancestor "$branch" "origin/$integration_branch" 2>/dev/null; then
              slog "[worktree-sweep] skipped $wt: no merged PR found and not merged into origin/$integration_branch ($tags)"
              continue   # not merged (or a git error) — never remove
            fi
            # A branch just cut from origin/<integration_branch>, before its agent has committed anything, is
            # trivially an "ancestor" of it too — merge-base --is-ancestor says yes for a fresh, still-in-use
            # worktree. Skip (never sweep) a tip that sits ON the integration branch's own first-parent line: that
            # is a fresh/never-diverged branch, or one fast-forwarded in with no side-branch commit of its own —
            # either way, nothing distinguishes "safe to delete" from "just cut, may be in use", so leave it. Only a
            # branch that was merged in as a real merge commit's side parent (not on the first-parent line) proceeds.
            tip=$(git -C "$local_path" rev-parse "$branch" 2>/dev/null) || { slog "[worktree-sweep] skipped $wt: could not resolve $branch ($tags)"; continue; }
            # A here-string, not a pipe: under `set -o pipefail` (supervisor.sh), a `printf | grep -q` pipeline can
            # SIGPIPE the writer once grep finds its match, which pipefail then reads as "no match" — silently
            # defeating this guard on a large history. <<< has no pipe, so pipefail cannot touch it.
            if grep -qxF "$tip" <<< "$fp_history"; then
              slog "[worktree-sweep] skipped $wt: no commits of its own (fresh branch, may be in use) ($tags)"
              continue
            fi
          fi
          # Issue-open guard (#492): resolve an issue number from EITHER the worktree directory's own name or the
          # branch name (checking both only ever adds a skip, never a removal — see the function header comment);
          # a worktree/branch mapping to no issue number at all (release/promo/review/etc.) skips this guard
          # entirely and keeps the merge/ancestor-only behavior above, unchanged.
          issue_num=$(_issue_num_from "${wt##*/}")
          [ -n "$issue_num" ] || issue_num=$(_issue_num_from "$branch")
          if [ -n "$issue_num" ]; then
            issue_state=$(gh issue view "$issue_num" --json state --jq .state --repo "$remote_repo" 2>/dev/null)
            case "$issue_state" in
              [Cc][Ll][Oo][Ss][Ee][Dd]|[Mm][Ee][Rr][Gg][Ee][Dd])
                : # confirmed closed — proceed to the uncommitted-work check below, same as any other merged branch
                ;;
              [Oo][Pp][Ee][Nn])
                slog "[worktree-sweep] $skip_word $wt: issue #$issue_num is OPEN (branch $branch, $tags)"
                continue
                ;;
              *)
                # Anything else — a `gh` failure (non-zero exit), empty output, "null", or an unrecognised state
                # string — fails closed: never remove without an explicit, confirmed-closed issue.
                fail_closed_count=$((fail_closed_count + 1))
                slog "[worktree-sweep] $skip_word $wt: gh issue view #$issue_num did not confirm closed (state='$issue_state'); fail-closed (branch $branch, $tags)"
                pipeline_event worktree_sweep_gh_fail --arg level warn --arg route worktree-sweep --arg release "$rel" \
                  --arg repo "$owner_repo" --arg branch "$branch" --argjson issue "$issue_num" 2>/dev/null || true
                continue
                ;;
            esac
          fi
          st=$(git -C "$wt" status --porcelain 2>/dev/null) || { slog "[worktree-sweep] skipped $wt: git status failed ($tags)"; continue; }
          ok=1; first_bad=""
          if [ -n "$st" ]; then
            while IFS= read -r line; do
              [ -n "$line" ] || continue
              p="${line:3}"
              case "$p" in
                package-lock.json|pnpm-lock.yaml|yarn.lock|.DS_Store|*.xcodeproj/*|supabase/.temp/*) ;;
                *) ok=0; first_bad="$p"; break ;;
              esac
            done <<< "$st"
          fi
          if [ "$ok" -ne 1 ]; then
            slog "[worktree-sweep] skipped $wt: uncommitted work ($first_bad) ($tags)"
            continue
          fi
          if [ "${WORKTREE_SWEEP_DRY_RUN:-0}" = 1 ]; then
            slog "[worktree-sweep] would-remove $owner_repo $wt ($branch) ($tags)"
            continue
          fi
          if git -C "$local_path" worktree remove --force "$wt" 2>>"${SLOG:-/dev/null}"; then
            git -C "$local_path" branch -D "$branch" >/dev/null 2>&1 || true
            slog "[worktree-sweep] removed $owner_repo $wt ($branch) ($tags)"
          else
            slog "[worktree-sweep] failed to remove $wt ($branch); left in place ($tags)"
          fi
          ;;
      esac
    done < <(git -C "$local_path" worktree list --porcelain 2>/dev/null; printf '\n')
  done
  # More than one fail-closed skip in the same tick is a real pattern (not a single rate-limit blip) — alert once.
  if [ "$fail_closed_count" -gt 1 ]; then worktree_sweep_alert "$fail_closed_count"; fi
  return 0   # explicit: a sweep tick with 0 or 1 fail-closed skips would otherwise leave the `if` above's own
             # (false, non-zero) test result as this function's exit status — harmless under supervisor.sh's
             # `set -uo pipefail` (no `-e`, and the caller doesn't branch on this call's exit), but a function
             # whose normal, no-op outcome reads as failure is a foot-gun for the next caller that does check it.
}

# worktree_sweep_alert <count> — best-effort Slack alert (existing SLACK_WEBHOOK_URL) for #492's fail-closed path:
# a `gh issue view` lookup failure during sweep_stale_worktrees that recurred for more than one worktree in the
# same tick. Host and count only — no repo, branch, or issue text — avoiding alert spam on a single blip while
# still surfacing a real pattern. Silent when no webhook is configured. Never fails the caller.
worktree_sweep_alert() {
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"worktree-sweep: gh issue-open check failed (fail-closed) for ${1:-0} worktrees this tick, host $(hostname -s)\"}" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}

# claim_foreign_owner <self-host> [before-ts] — #587: the ONE ownership rule. stdin is a JSON array of claim comments
# [{b: body, t: createdAt}]; prints the host of the latest claim posted before [before-ts] (default: all) when that host is not
# <self-host>, else nothing. Callers apply it only while agent-in-progress is on: then that host owns the run, whatever the
# claim's age (a run's claim is posted once at launch, so a time window would hand a live run to the other machine).
# Used by reconcile (supervisor.sh) and by claim_winner / claim_winner_rest.
claim_foreign_owner() {
  jq -r --arg self "$1" --arg before "${2:-}" \
    '[.[] | select($before == "" or .t < $before)] | sort_by(.t) | last | (.b // "" | split(" ") | .[3] // "") | select(. != "" and . != $self)'
}

# claim_pick <label_on 0|1> <window-cutoff-ts> — #587: stdin as above; prints the winning host (empty if none).
# Label on and the latest claim before this host's own claim names another host: that host wins, whatever its age.
# Otherwise (fresh race, own restart, no label) the earliest claim inside the window wins, unchanged. A dead owner with the
# label left on is NOT auto-taken-over: the takeover path is `launcher.sh --force`, which skips arbitration.
claim_pick() {
  local data own_t owner self; data=$(cat); self=$(hostname -s)
  if [ "$1" = 1 ]; then
    own_t=$(printf '%s' "$data" | jq -r --arg self "$self" '[.[] | select((.b | split(" ") | .[3]) == $self)] | sort_by(.t) | last | .t // ""') || return 1
    owner=$(printf '%s' "$data" | claim_foreign_owner "$self" "$own_t") || return 1
    if [ -n "$owner" ]; then printf '%s\n' "$owner"; return 0; fi
  fi
  printf '%s' "$data" | jq -r --arg c "$2" '[.[] | select(.t > $c)] | sort_by(.t) | first | .b // "" | split(" ") | .[3] // ""'
}

# claim_fail <issue> <stage> — records claim_lookup_failed (issue, stage, release=<lib SHA>, environment=<host>,
# route=claim-arbitration) and sends the Slack alert. Never fails the caller.
_CLAIM_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
claim_fail() {
  pipeline_event claim_lookup_failed --argjson issue "${1:-0}" --arg stage "$2" \
    --arg release "$(git -C "$_CLAIM_LIB_DIR" rev-parse HEAD 2>/dev/null || echo unknown)" \
    --arg environment "$(pipeline_host)" --arg route claim-arbitration
  claim_alert "$1" "$2"
  return 0
}

# claim_withdraw <claims json on stdin> <winner> — a host that lost arbitration deletes its own latest claim comment, so a
# loser never stays in the history: the owner's later restart then sees its own claim as the latest prior one (#587).
# Best-effort (a failed delete only leaves the old behaviour). Records are {b, t, u: comment URL}.
claim_withdraw() {
  local self u repo id; self=$(hostname -s)
  [ -n "$1" ] && [ "$1" != "$self" ] || return 0
  u=$(jq -r --arg self "$self" '[.[] | select((.b | split(" ") | .[3]) == $self)] | sort_by(.t) | last | .u // ""' 2>/dev/null) || return 0
  repo=$(printf '%s' "$u" | sed -n 's|^https://[^/]*/\([^/]*/[^/]*\)/.*#issuecomment-[0-9]*$|\1|p')
  id=$(printf '%s' "$u" | sed -n 's|.*#issuecomment-\([0-9]*\)$|\1|p')
  [ -n "$repo" ] && [ -n "$id" ] || return 0
  GH_NOCACHE=1 gh api -X DELETE "repos/$repo/issues/comments/$id" >/dev/null 2>&1 </dev/null || true
}

# claim_winner <local_path> <issue> [owner/repo] — prints the winning host (see claim_pick); empty if no claim. Shared by
# dispatch and hand launch (#217). The optional repo reads a claim on an issue of a repo other than the checkout's (the goal
# registry issue, #320): it carries no label, so the window rule applies unchanged. A failed comment/label read returns 1,
# prints nothing and records claim_lookup_failed, so callers fail closed. A losing host withdraws its own claim (claim_withdraw).
# `launcher.sh --force` skips arbitration entirely: it is the only takeover of a run whose owner died with the label on.
claim_winner() {
  local path=$1 issue=$2 repo_arg="" cutoff out lab=0 win
  [ -z "${3:-}" ] || repo_arg="--repo $3"
  cutoff=$(python3 -c "import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=int(sys.argv[1]))).strftime('%Y-%m-%dT%H:%M:%SZ'))" "${CLAIM_WINDOW_SECS:-600}") \
    || { claim_fail "$issue" cutoff; return 1; }
  out=$(cd "$path" && GH_NOCACHE=1 gh issue view "$issue" $repo_arg --json comments,labels \
    --jq "{lab: ([.labels[]?.name] | index(\"${LABEL_IN_PROGRESS:-agent-in-progress}\") != null), claims: [.comments[] | select(.body | startswith(\"**[supervisor] NOTE** claim: \")) | {b: .body, t: .createdAt, u: .url}]}" 2>/dev/null) \
    || { claim_fail "$issue" gh; return 1; }
  [ -n "${3:-}" ] || [ "$(printf '%s' "$out" | jq -r '.lab' 2>/dev/null)" != true ] || lab=1
  win=$(printf '%s' "$out" | jq -c '.claims' | claim_pick "$lab" "$cutoff") || { claim_fail "$issue" pick; return 1; }
  printf '%s' "$out" | jq -c '.claims' | claim_withdraw "$win"
  printf '%s\n' "$win"
}

# claim_winner_rest <owner/repo> <issue> — #438: claim_winner over REST (the supervisor's launch funnel must keep working while GraphQL
# is exhausted, #387). Same rule (#587), same fail-closed return 1 on an unreadable comment list or label read, same withdraw.
claim_winner_rest() {
  local cutoff out labels lab=0 win
  cutoff=$(python3 -c "import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=int(sys.argv[1]))).strftime('%Y-%m-%dT%H:%M:%SZ'))" "${CLAIM_WINDOW_SECS:-600}") \
    || { claim_fail "$2" cutoff; return 1; }
  out=$(set -o pipefail; GH_NOCACHE=1 gh api "repos/$1/issues/$2/comments?per_page=100" --paginate 2>/dev/null | jq -cs \
    '[.[][] | select(.body | startswith("**[supervisor] NOTE** claim: ")) | {b: .body, t: (.created_at // .createdAt), u: .html_url}]') \
    || { claim_fail "$2" gh; return 1; }
  labels=$(set -o pipefail; GH_NOCACHE=1 gh api "repos/$1/issues/$2" 2>/dev/null | jq -r '[.labels[]?.name] | join(",")') \
    || { claim_fail "$2" label; return 1; }
  case ",$labels," in *",${LABEL_IN_PROGRESS:-agent-in-progress},"*) lab=1 ;; esac
  win=$(printf '%s' "$out" | claim_pick "$lab" "$cutoff") || { claim_fail "$2" pick; return 1; }
  printf '%s' "$out" | claim_withdraw "$win"
  printf '%s\n' "$win"
}

# canonicalize_repo_lists — a repo renamed on GitHub keeps redirecting for `gh repo view` but `gh issue list -R <old>` returns []
# (2026-10-19: quoting-tool -> sales-tool blinded the supervisor). For every DISPATCH_REPOS / SCAN_ONLY_REPOS entry, resolve the
# canonical owner/name with `gh repo view` (cached 1h in $PIPE/repo-canon) and rewrite the entry in place; log a loud WARN on a
# rename or on a repo that cannot be resolved (entry kept as configured). Uses slog when defined, else stderr.
repo_canon() {  # repo_canon <owner/repo> -> canonical owner/name (cached 1h in $PIPE/repo-canon); empty when unresolvable
  local cdir="${PIPE:-$HOME/.claude/pipeline}/repo-canon" cf canon=""
  mkdir -p "$cdir" 2>/dev/null; cf="$cdir/${1//\//__}"
  if [ -f "$cf" ] && [ -n "$(find "$cf" -mmin -60 2>/dev/null)" ]; then canon=$(cat "$cf"); fi
  if [ -z "$canon" ]; then
    canon=$(gh repo view "$1" --json nameWithOwner --jq .nameWithOwner 2>/dev/null)
    case "$canon" in */*) printf '%s' "$canon" > "$cf" ;; *) canon="" ;; esac
  fi
  printf '%s' "$canon"
}
canonicalize_repo_lists() {
  local arr i entry slug rest canon
  for arr in DISPATCH_REPOS SCAN_ONLY_REPOS; do
    eval "[ \${#$arr[@]} -gt 0 ]" 2>/dev/null || continue
    eval "n=\${#$arr[@]}"
    for ((i = 0; i < n; i++)); do
      eval "entry=\${$arr[$i]}"
      slug="${entry%%:*}"; rest=""; [ "$slug" != "$entry" ] && rest=":${entry#*:}"
      canon=$(repo_canon "$slug")
      if [ -z "$canon" ]; then
        _canon_warn "WARN [repo-canon] $arr entry '$slug' does not resolve on GitHub (deleted, renamed without redirect, or no access); it will return nothing until fixed"
      elif [ "$canon" != "$slug" ]; then
        _canon_warn "WARN [repo-canon] $arr entry '$slug' was renamed to '$canon'; using '$canon' (fix config.local.sh)"
        eval "$arr[$i]=\"\$canon\$rest\""
      fi
    done
  done
}
_canon_warn() { if declare -F slog >/dev/null 2>&1; then slog "$1"; else echo "$1" >&2; fi; }

# pm_closing_reject <comments json on stdin> → the Reason of the issue's LATEST product-manager routing marker when it
# is a REJECTED that closes the issue (not-a-bug | cannot-reproduce | duplicate of #N), else nothing. The supervisor's
# spec-only run (3c) uses it so a spec run that ends in "duplicate of #N" closes the issue as not planned, the same
# outcome the orchestrator gives it, instead of being retried or moved to agent-proposed (#2016, 2026-10-31).
pm_closing_reject() {
  jq -r --arg re "$(marker_re product-manager)" '[.comments[].body | split("\n") | select(.[0] | test($re))] | last // []
    | select((.[0] // "") | test("^\\*\\*\\[product-manager\\] REJECTED"))
    | (.[1] // "") | select(test("^Reason: (not-a-bug|cannot-reproduce|duplicate of #[0-9]+)")) | sub("^Reason: "; "")' 2>/dev/null
}

# --- Daily launch cap for automatically released Sentry tickets (#182) -------------------------------------------
# $PIPE/sentry-launches.log is append-only. A launch of a `sentry-auto-go` ticket is "<epoch> <owner/repo> <issue>"; a launch
# counted when it was queued and then dropped before it started is cancelled by "<epoch> <owner/repo> <issue> released".
# Local state only: the cap never costs a GitHub call. Used by launcher.sh (the refusal, the append) and by the
# supervisor's step 5 (the pre-check that keeps a capped ticket from getting a claim comment). Any relaunch of a ticket
# that already holds an unreleased launch line in the window (a supervisor restart or queue drain through do_launch, or a
# hand / delivery-lead relaunch through launcher.sh after a hold) is not counted again and is never refused by the cap
# (#688): sentry_cap_gate passes it and launcher.sh appends no second line.

# sentry_launch_count <owner/repo> [<issue>] — prints how many launches of that repo (with <issue>: of that ticket only) lie
# inside the last 86400 s, each `released` line cancelling the latest launch line of its ticket. A missing log is 0. Returns 1, printing nothing, when the log
# exists but cannot be read (callers fail closed). Lines of any other shape are not counted (an `exempt` line, #781, has four
# fields and is one of them); repo names compare case-insensitively (GitHub's rule). SENTRY_CAP_NOW (epoch) replaces the clock (tests).
sentry_launch_count() {
  local n
  [ -e "$PIPE/sentry-launches.log" ] || { echo 0; return 0; }
  n=$(_sentry_launch_scan "$1" "${2:-}" count) || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  echo "$n"
}

# _sentry_launch_scan <owner/repo> <issue or ""> <count|times> — the one reader of the launch log. `count`: the number
# sentry_launch_count prints; `times`: the epochs of those same launches, oldest first, one per line. Returns 1 when the log
# cannot be read.
_sentry_launch_scan() {
  local r
  [ -f "$PIPE/sentry-launches.log" ] && [ -r "$PIPE/sentry-launches.log" ] || return 1
  r=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  awk -v r="$r" -v iss="${2:-}" -v mode="$3" -v min="$(( ${SENTRY_CAP_NOW:-$(date +%s)} - 86400 ))" '
    (NF == 3 || NF == 4) && $1 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && tolower($2) == r && (iss == "" || $3 == iss) {
      if (NF == 3) { n[$3]++; t[$3 "," n[$3]] = $1 }
      else if ($4 == "released" && n[$3] > 0) n[$3]--
    }
    END { for (i in n) for (j = 1; j <= n[i]; j++) if ((t[i "," j] + 0) > (min + 0)) { c++; if (mode == "times") print t[i "," j] + 0 } if (mode == "count") print c + 0 }'     "$PIPE/sentry-launches.log" 2>/dev/null | { if [ "$3" = times ]; then sort -n; else cat; fi; }
  [ "${PIPESTATUS[0]}" = 0 ]
}

# sentry_launch_record <owner/repo> <issue> — appends the launch line; returns 1 when the append failed.
sentry_launch_record() {
  { printf '%s %s %s\n' "$(date +%s)" "$1" "$2" >> "$PIPE/sentry-launches.log"; } 2>/dev/null
}

# sentry_slot_release <queue entry json> — a launch that was counted when it was queued (launcher.sh found no free slot
# and wrote the entry with a sentry_slot key) and is dropped before it ever started gives its place back: one `released`
# line. No-op for any other entry. Call it before removing the entry. Never fails the caller.
sentry_slot_release() {
  local slot issue
  [ -f "$1" ] || return 0
  slot=$(jq -r '(.sentry_slot // "") | tostring' "$1" 2>/dev/null) || return 0
  issue=$(jq -r '(.issue // "") | tostring' "$1" 2>/dev/null) || return 0
  case "$slot" in */*) ;; *) return 0 ;; esac
  case "$slot" in *[!A-Za-z0-9._/-]*) return 0 ;; esac
  case "$issue" in ''|*[!0-9]*) return 0 ;; esac
  { printf '%s %s %s released\n' "$(date +%s)" "$slot" "$issue" >> "$PIPE/sentry-launches.log"; } 2>/dev/null || return 0
  if declare -F slog >/dev/null 2>&1; then slog "[sentry-cap] $slot#$issue — queued launch dropped before it started, its place in the daily window is released"; fi
  return 0
}

# sentry_cap_lock <owner/repo> — serialises the gate-to-append section of a sentry-auto-go launch across processes on this
# host: without it two launchers can both read "one place left" and both launch. mkdir is the lock (atomic, and present on
# macOS, which has no file-lock binary) and "<pid> <epoch>" inside names the holder. A lock whose holder is gone, or older than
# SENTRY_CAP_LOCK_STALE_SECS (default 600; a launch holds it through the claim settle wait, some 20 s), is taken over by
# an atomic rename. Waits up to SENTRY_CAP_LOCK_WAIT_SECS (default 60), then returns 1
# and the caller refuses the launch. Sets SENTRY_CAP_LOCK; sentry_cap_unlock removes only a lock this process holds.
SENTRY_CAP_LOCK=""
sentry_cap_lock() {
  local d own pid ts now waited=0
  d="$PIPE/sentry-cap-$(printf '%s' "$1" | tr '[:upper:]/' '[:lower:]_').lock"
  while :; do
    if mkdir "$d" 2>/dev/null; then
      echo "$$ $(date +%s)" > "$d/owner" 2>/dev/null || true
      SENTRY_CAP_LOCK=$d; return 0
    fi
    own=$(cat "$d/owner" 2>/dev/null) || own=""
    pid=${own%% *}; ts=${own##* }; now=$(date +%s)
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    case "$ts" in ''|*[!0-9]*) ts="" ;; esac
    if { [ -n "$pid" ] && ! ps -p "$pid" >/dev/null 2>&1; } \
       || { [ -n "$ts" ] && [ $(( now - ts )) -ge "${SENTRY_CAP_LOCK_STALE_SECS:-600}" ]; } \
       || { [ -z "$pid" ] && [ -n "$(find "$d" -maxdepth 0 -mmin +10 2>/dev/null)" ]; }; then
      # Take it away with one atomic rename, so two waiters cannot both remove it. What was moved is removed only when it still
      # names the stale holder: if another waiter was faster and this is already its fresh lock, it goes back untouched.
      if mv "$d" "$d.stale.$$" 2>/dev/null; then
        if [ "$(cat "$d.stale.$$/owner" 2>/dev/null)" = "$own" ]; then rm -rf "$d.stale.$$" 2>/dev/null; continue; fi
        { [ ! -e "$d" ] && mv "$d.stale.$$" "$d" 2>/dev/null; } || rm -rf "$d.stale.$$" 2>/dev/null
      fi
    fi
    [ "$waited" -lt "${SENTRY_CAP_LOCK_WAIT_SECS:-60}" ] || return 1
    sleep 1; waited=$((waited + 1))
  done
}
sentry_cap_unlock() {
  [ -n "${SENTRY_CAP_LOCK:-}" ] || return 0
  local own; own=$(cat "$SENTRY_CAP_LOCK/owner" 2>/dev/null) || own=""
  if [ "${own%% *}" = "$$" ]; then rm -rf "$SENTRY_CAP_LOCK" 2>/dev/null || true; fi
  SENTRY_CAP_LOCK=""; return 0
}

# sentry_cap_fail <owner/repo> <issue> <what happened> — a launch-log or label read (or the append) failed: one line
# tagged release=<commit SHA> environment=<host> route=sentry-launch-cap (slog when the caller has it, stderr otherwise),
# one events row, and one alert on the existing Slack webhook (the supervisor's autoretry_alert when it is defined), at
# most hourly per host: the supervisor would otherwise repeat it every tick. Repo, issue number and the failing step
# only: never file content, labels or command output. Always returns 0; refusing the launch is the caller's job.
sentry_cap_fail() {
  local rel host line now last
  rel=$(git -C "$_CLAIM_LIB_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
  host=$(hostname -s 2>/dev/null || echo unknown)
  line="[sentry-cap] $1#$2 — $3: release=$rel environment=$host route=sentry-launch-cap"
  if declare -F slog >/dev/null 2>&1; then slog "$line"; else echo "$line" >&2; fi
  pipeline_event error --arg level error --arg route sentry-launch-cap --arg release "$rel" --arg environment "$host" \
    --arg repo "$1" --argjson issue "$2" --arg msg "$3"
  now=$(date +%s); last=$(cat "$PIPE/sentry-cap-alert.last" 2>/dev/null) || last=""
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( now - last )) -ge 3600 ] || return 0
  echo "$now" > "$PIPE/sentry-cap-alert.last" 2>/dev/null || true
  if declare -F autoretry_alert >/dev/null 2>&1; then autoretry_alert "$2" "$3" sentry-launch-cap || true; return 0; fi
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-type: application/json' \
    --data "$(jq -nc --arg t "sentry launch cap: $3 for $1#$2: release=$rel environment=$host route=sentry-launch-cap" '{text:$t}')" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
  return 0
}

# sentry_ci_critical <labels, comma-joined> — 0 when the ticket carries LABEL_CI_CRITICAL (#781): a sentry-auto-go ticket
# with that label is exempt from the daily cap. The label alone decides; it is never read from a ticket body.
sentry_ci_critical() {
  case ",$1," in *",${LABEL_CI_CRITICAL:-ci-critical},"*) return 0 ;; esac
  return 1
}

# sentry_launch_record_exempt <owner/repo> <issue> — appends "<epoch> <owner/repo> <issue> exempt" (#781): an audit line for a
# cap-exempt launch. It has four fields and is not "released", so sentry_launch_count never counts it; returns 1 on failure.
sentry_launch_record_exempt() {
  { printf '%s %s %s exempt\n' "$(date +%s)" "$1" "$2" >> "$PIPE/sentry-launches.log"; } 2>/dev/null
}

# sentry_cap_record <owner/repo> [<held issue>...] — prints the status-page record of a repo's cap hold (#781) as one JSON
# line, {repo,count,max,resets_at,held}, and nothing when the repo is under the cap. Counted live from the launch log (never
# trusted from a file a supervisor tick wrote earlier). resets_at (UTC ISO) is when the cap frees: the (count - max + 1)th
# oldest counted launch ages past 24 h, which is the oldest launch whenever count equals max, the normal case. Returns 1 when
# the log cannot be read. SENTRY_CAP_NOW (epoch) replaces the clock (tests).
sentry_cap_record() {
  local repo=$1 max n times at; shift
  max=${SENTRY_AUTO_GO_DAILY_CAP:-10}; case "$max" in ''|*[!0-9]*) max=10 ;; esac
  n=$(sentry_launch_count "$repo") || return 1
  [ "$n" -ge "$max" ] || return 0
  times=$(_sentry_launch_scan "$repo" "" times) || return 1
  at=$(printf '%s\n' "$times" | sed -n "$(( n - max + 1 ))p")
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$@" | jq -Rn --arg repo "$repo" --argjson count "$n" --argjson max "$max" --argjson at "$at" \
    '{repo: $repo, count: $count, max: $max, resets_at: (($at + 86400) | todate),
      held: [inputs | select(test("^[0-9]+$")) | tonumber]}' 2>/dev/null
}

# sentry_cap_held_file <owner/repo> — the file the supervisor leaves for the status page (#781): the tickets of that repo the cap
# is holding, {repo, held:[issue...]}. Only the list: count and reset time are recounted from the launch log when it is read.
sentry_cap_held_file() { printf '%s/sentry-cap-held.%s.json' "$PIPE" "$(printf '%s' "$1" | tr '[:upper:]/' '[:lower:]_')"; }

# sentry_cap_held_write <owner/repo> [<issue>...] — atomic replace; returns 1 on a write failure (logged, never fatal).
sentry_cap_held_write() {
  local f tmp repo=$1; shift
  f=$(sentry_cap_held_file "$repo"); tmp="$f.tmp.$$"
  if printf '%s\n' "$@" | jq -Rnc --arg repo "$repo" '{repo: $repo, held: [inputs | select(test("^[0-9]+$")) | tonumber]}' > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null; then return 0; fi
  rm -f "$tmp" 2>/dev/null
  if declare -F slog >/dev/null 2>&1; then slog "[sentry-cap] $repo — cap-hold file write failed; the status page will not list the held tickets"; fi
  return 1
}

sentry_cap_held_clear() { rm -f "$(sentry_cap_held_file "$1")" 2>/dev/null; return 0; }

# sentry_cap_gate <owner/repo> <issue> — 0: under SENTRY_AUTO_GO_DAILY_CAP, may launch. 3: at or above it (nothing is
# logged here; the caller words its own refusal). 1: the launch log could not be read — already reported through
# sentry_cap_fail, the caller must not launch. Sets SENTRY_CAP_N (launches counted), SENTRY_CAP_MAX (the cap) and
# SENTRY_CAP_COUNTED (1 when <issue> already has an unreleased launch line in the window: such a relaunch passes with the
# window full and the caller must not append a second line, #688).
sentry_cap_gate() {
  SENTRY_CAP_MAX=${SENTRY_AUTO_GO_DAILY_CAP:-10}; SENTRY_CAP_N=""; SENTRY_CAP_COUNTED=0
  case "$SENTRY_CAP_MAX" in ''|*[!0-9]*) SENTRY_CAP_MAX=10 ;; esac
  SENTRY_CAP_N=$(sentry_launch_count "$1") || { SENTRY_CAP_N=""; sentry_cap_fail "$1" "$2" "launch log read failed, not launched"; return 1; }
  local mine
  mine=$(sentry_launch_count "$1" "$2") || { SENTRY_CAP_N=""; sentry_cap_fail "$1" "$2" "launch log read failed, not launched"; return 1; }
  if [ "$mine" -gt 0 ]; then SENTRY_CAP_COUNTED=1; return 0; fi
  [ "$SENTRY_CAP_N" -lt "$SENTRY_CAP_MAX" ] || return 3
  return 0
}

# ---- leftover process trees (#897) ----------------------------------------------------------------------------------------
# hooks/proc-reap.py ends the process trees agents leave behind (see its header). These wrappers add the observability:
# proc_reap_alert <route> <fixed message> — a failure of the cleanup itself: Sentry (release = commit SHA, environment = host,
# route) plus one Slack line on the existing SLACK_WEBHOOK_URL. Fixed phrases only: never a process environment or argv.
proc_reap_py() { local f; f="${PROC_REAP_PY:-$_CLAIM_LIB_DIR/../../hooks/proc-reap.py}"; [ -f "$f" ] || f="$HOME/.claude/hooks/proc-reap.py"; printf '%s' "$f"; }
proc_reap_slack() {  # <text>
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  curl -s --max-time 10 -X POST -H 'Content-Type: application/json' --data "$(jq -nc --arg t "$1" '{text:$t}')" \
    "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 </dev/null || true
}
proc_reap_alert() {
  local rel env; rel=$(git -C "$_CLAIM_LIB_DIR" rev-parse HEAD 2>/dev/null || echo unknown); env=$(pipeline_host)
  sentry_report "proc-reap: $2" "$1" "$rel" "$env"
  proc_reap_slack "proc-reap failed on $env ($1, release ${rel:0:7}): $2"
  return 0
}
# orphan_sweep — the supervisor tick's backstop (proc-reap.py --sweep). One Slack line when it ended something (count and oldest
# age), an alert when the sweep itself failed. Never fails the caller.
orphan_sweep() {
  local py out rc n oldest
  py=$(proc_reap_py); [ -f "$py" ] || return 0
  out=$(_ad_bounded 90 python3 "$py" --sweep --min-age "${ORPHAN_REAP_MIN_AGE:-900}" --pid-dir "$PIPE" \
          --log "$LOGDIR/proc-reap.log" --report "$LOGDIR/orphans-left.txt"); rc=$?   # 124: ran past the 90 s wall bound
  if [ "$rc" -ne 0 ]; then proc_reap_alert supervisor/orphan-sweep "orphan sweep failed (exit $rc)"; return 0; fi
  n=$(printf '%s\n' "$out" | grep -c '^END ')
  [ "$n" -gt 0 ] || return 0
  oldest=$(printf '%s\n' "$out" | sed -n 's/^END pid=[0-9]* age=\([0-9]*\)s.*/\1/p' | sort -n | tail -1)
  proc_reap_slack "orphan sweep on $(pipeline_host): ended $n leftover process tree(s), oldest ${oldest:-0}s"
  return 0
}
