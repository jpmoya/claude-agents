#!/bin/bash
# Goal-bound delivery lead library (#193), sourced by deliver.sh (and supervisor.sh from #195).
# A goal is a registry issue on GitHub (label delivery-goal); $PIPE/goal-<id>.* is only a host-local cache.
# GitHub calls here are REST (`gh api`, writes included) — the GraphQL budget is the one that ran out in #57 —
# except the per-ticket marker read (latest_marker via supervisor.sh, REST since #388), once per ticket per sync.
# Needs config.sh + pipeline-lib.sh (pipeline_host, SETSID) sourced first; bash 3.2 compatible.

_GOAL_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GOAL_REGISTRY_REPO="${GOAL_REGISTRY_REPO:-jpmoya/claude-agents}"
GOAL_RECENT_DAYS=7
GOAL_LABEL_COLOR="${GOAL_LABEL_COLOR:-5319e7}"   # same colour in every repo (#319)

# goal_label_name <title> -> the goal label "goal: <short>" (#319). short = title with whitespace collapsed, commas and
# control chars removed, trimmed; over 37 chars it is cut at the last word boundary at or before 37 (hard cut at 37
# when there is no space); trailing punctuation trimmed. Max 43 chars, so " (done)" (7) still fits GitHub's 50.
goal_label_name() {
  local s head
  s=$(printf '%s' "${1:-}" | tr '\t\n\r' '   ' | tr -d '[:cntrl:]' | tr -d ',' | tr -s ' ')
  s="${s# }"; s="${s% }"
  if [ "${#s}" -gt 37 ]; then
    if [ "${s:37:1}" = " " ]; then s="${s:0:37}"
    else
      head="${s:0:37}"
      case "$head" in *" "*) s="${head% *}" ;; *) s="$head" ;; esac
    fi
  fi
  s=$(printf '%s' "$s" | sed -E 's/[[:space:].,;:!?-]+$//')
  [ -n "$s" ] || { echo "cannot build a goal label from title '${1:-}'" >&2; return 1; }
  printf 'goal: %s\n' "$s"
}

_goal_uri() { jq -rn --arg s "$1" '$s | @uri'; }
_goal_is_bi() { case "$1" in */Business-Intelligence) return 0 ;; esac; return 1; }
# direct_route_repo (#632) comes from config.sh, which every entry point sources first; a harness that sources this file alone gets the empty rule
type direct_route_repo >/dev/null 2>&1 || direct_route_repo() { return 1; }

# Renamed repos (#792). skills/ticket-intake/repo-aliases.txt ("<old owner/repo> <new owner/repo>" per line, no network) is the one
# alias list; it is read only here for goals. New specs and ids use the current repo name; an id stored under an old name
# (Benjis-Plants_benjis-quoting-tool-ms-112, Benjis-Plants_scheduler-fb-feedback) is the same goal as its current-name twin.
# Nothing in the registry, in $PIPE or on the status page is rewritten: lookups match through the alias, nothing else changes.
GOAL_REPO_ALIASES_FILE="${GOAL_REPO_ALIASES_FILE:-$_GOAL_LIB_DIR/../ticket-intake/repo-aliases.txt}"

# goal_repo_current <owner/repo> -> the current name when it is a listed old name (case-insensitive), else the input unchanged
goal_repo_current() {
  local out
  out=$(awk -v w="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" '/^[[:space:]]*#/ { next } NF == 2 && tolower($1) == w { print $2; exit }' "$GOAL_REPO_ALIASES_FILE" 2>/dev/null)
  printf '%s\n' "${out:-$1}"
}

# _goal_id_alias_pairs -> JSON [[old id prefix, new id prefix], ...]; "<owner>_<repo>" with the goal_id character rule
_goal_id_alias_pairs() {
  awk '/^[[:space:]]*#/ { next } NF == 2 { gsub(/[^A-Za-z0-9._-]/, "_", $1); gsub(/[^A-Za-z0-9._-]/, "_", $2); print $1 "\t" $2 }' "$GOAL_REPO_ALIASES_FILE" 2>/dev/null \
    | jq -Rsc 'split("\n") | map(select(. != "") | split("\t"))' 2>/dev/null || printf '[]\n'
}

# jq: `cur` maps an id to its current-name form through $p (_goal_id_alias_pairs): old "<owner>_<repo>" prefix, only before "-<ms|msall|t|fb>-"
_GOAL_ID_CUR_JQ='def cur: . as $i | (first($p[] | . as $q | select(($i | ascii_downcase | startswith(($q[0] | ascii_downcase) + "-")) and ($i[($q[0] | length) + 1:] | test("^(ms|msall|t|fb)-")))) as $m | $m[1] + $i[($m[0] | length):]) // $i;
'
# goal_id_current <id> -> the id with an old repo name replaced by the current one (only the "<owner>_<repo>-<ms|msall|t|fb>-" form
# goal_id writes); any other id (label-, proj-, current names) is printed unchanged
goal_id_current() {
  local pairs
  pairs=$(_goal_id_alias_pairs)
  jq -rn --arg id "$1" --argjson p "$pairs" "$_GOAL_ID_CUR_JQ"'$id | cur'
}

# goal_id_audit -> "<registry issue>\t<state: open|closed>\t<id>\t<current id>" for every registry goal whose id still carries an
# old repo name (read-only: the registry, nothing is written). Empty output = no goal depends on the alias.
goal_id_audit() {
  local j pairs
  j=$(_goal_registry_json all) || { echo "cannot read the goal registry" >&2; return 1; }
  pairs=$(_goal_id_alias_pairs)
  printf '%s' "$j" | jq -r --argjson p "$pairs" "$_GOAL_ID_CUR_JQ"'
    .[] | select((.id | cur) != .id) | "\(.issue)\t\(.state)\t\(.id)\t\(.id | cur)"'
}

# goal_parse <spec> -> "repo<TAB>kind<TAB>ref" (kind: ms | msall | t | fb | label | proj); exit 1 when malformed.
# A repo named by an old (pre-rename) name is printed under its current name (#792).
# owner/repo:feedback (kind fb) is the standing staff-feedback goal (#472): scope = the repo's user-feedback tickets that are
# not in the scope of another live goal (#517: not "in no milestone" — the product-manager gives every ticket a milestone).
# label:<exact label name> is the cross-repo form (#319): repo is "-" (the repos live in the registry v2 block).
# project:<owner>/<number> (#736) is a GitHub Project whose issue items are the scope: repo "-", ref "<owner>/<number>".
# owner/repo:project:<number> is an alias for the project <number> of the repo's owner; both print the canonical ref.
_GOAL_FORMS="owner/repo:milestone:<n|title>, owner/repo:milestones:all, owner/repo:feedback, owner/repo#N, label:<name> or project:<owner>/<number>"
goal_parse() {
  local spec="${1:-}" re='^([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)(.*)$' pre='^([A-Za-z0-9._-]+)/([0-9]+)$' repo rest ref
  case "$spec" in
    label:*)
      ref="${spec#label:}"
      [ -n "$ref" ] || { echo "malformed goal '$spec': empty label name" >&2; return 1; }
      printf -- '-\tlabel\t%s\n' "$ref"; return 0 ;;
    project:*)
      ref="${spec#project:}"
      [[ "$ref" =~ $pre ]] || { echo "malformed goal '$spec': want project:<owner>/<number> (the number is digits)" >&2; return 1; }
      printf -- '-\tproj\t%s\n' "$ref"; return 0 ;;
  esac
  if ! [[ "$spec" =~ $re ]]; then echo "malformed goal '$spec' (want $_GOAL_FORMS)" >&2; return 1; fi
  repo=$(goal_repo_current "${BASH_REMATCH[1]}"); rest="${BASH_REMATCH[2]}"
  case "$rest" in
    '#'*)
      ref="${rest#\#}"
      case "$ref" in ''|*[!0-9]*) echo "malformed goal '$spec': ticket number must be digits" >&2; return 1 ;; esac
      printf '%s\tt\t%s\n' "$repo" "$ref" ;;
    ':milestones:all') printf '%s\tmsall\tall\n' "$repo" ;;
    ':feedback') printf '%s\tfb\tfeedback\n' "$repo" ;;
    ':project:'*)
      ref="${rest#:project:}"
      case "$ref" in ''|*[!0-9]*) echo "malformed goal '$spec': want project:<owner>/<number> (the number is digits)" >&2; return 1 ;; esac
      printf -- '-\tproj\t%s/%s\n' "${repo%%/*}" "$ref" ;;
    ':milestone:'*)
      ref="${rest#:milestone:}"
      [ -n "$ref" ] || { echo "malformed goal '$spec': empty milestone" >&2; return 1; }
      printf '%s\tms\t%s\n' "$repo" "$ref" ;;
    *) echo "malformed goal '$spec' (want $_GOAL_FORMS)" >&2; return 1 ;;
  esac
}

# Goal naming convention (JP, 2026-11-18): ONE string names a goal everywhere. The registry issue is "Goal: <Name>", its GitHub Project is
# "Goal: <Name>", the status page shows <Name>. <Name> is a short human name: no repo path, ticket reference or spec syntax, no second
# "Goal:" prefix. deliver.sh builds the registry title from the project's name at registration and refuses a project that breaks it.
# goal_title <name> -> "Goal: <name>"
goal_title() { printf 'Goal: %s\n' "$1"; }
# goal_name_of_title <title> -> the name: every leading "Goal: " removed (read side, lenient: a title without the prefix is its own name)
goal_name_of_title() {
  local t="$1"
  while [[ "$t" =~ ^[[:space:]]*[Gg]oal:[[:space:]]* ]]; do t="${t#"${BASH_REMATCH[0]}"}"; done
  t="${t%"${t##*[![:space:]]}"}"
  printf '%s\n' "$t"
}
# goal_title_check <title> -> exit 0 when the title is exactly "Goal: <Name>" with a valid short human name; else 1 with the reason on stderr
goal_title_check() {
  local t="$1" n
  case "$t" in "Goal: "*) ;; *) echo "must start with \"Goal: \"" >&2; return 1 ;; esac
  n="${t#"Goal: "}"
  [ -n "$n" ] || { echo "has no name after \"Goal: \"" >&2; return 1; }
  case "$n" in [Gg]oal:*) echo "repeats the \"Goal:\" prefix" >&2; return 1 ;; esac
  case "$n" in " "*|*" ") echo "has a leading or trailing space" >&2; return 1 ;; esac
  [ "${#n}" -le 80 ] || { echo "is longer than 80 characters" >&2; return 1; }
  if [[ "$n" == */* ]] || [[ "$n" =~ \#[0-9] ]] || [[ "$n" =~ :(milestones?|feedback|project)(:|$) ]] || [[ "$n" =~ ^(label|project): ]]; then
    echo "carries repo-path or spec syntax (use a short human name)" >&2; return 1
  fi
  return 0
}

# goal_nonproject_refusal <what> — the text deliver.sh dies with when asked to register a goal that is not a GitHub Project (JP, 2026-11-18:
# every goal is a project; milestone, label, ticket and feedback goals are no longer registered). hooks/block-nonproject-goal.sh carries
# the same recipe; keep the two in step.
goal_nonproject_refusal() {
  # the recipe lives in goal-register-recipe.txt (plain text: the goal scripts hold no `gh project` text, tests pin that)
  printf '%s\n' "refusing to register $1: every goal is registered as a GitHub Project (spec project:<owner>/<n>); milestone, label and ticket goals are no longer registered (only the standing owner/repo:feedback goal keeps its spec):"
  cat "$_GOAL_LIB_DIR/goal-register-recipe.txt" 2>/dev/null || echo "see skills/orchestrate/SKILL.md, \"Registering a goal\""
}

# goal_title_hint <project number> <owner> — how to rename a project to the naming convention (goal-title-hint.txt)
goal_title_hint() {
  sed -e "s/@N@/$1/" -e "s/@OWNER@/$2/" "$_GOAL_LIB_DIR/goal-title-hint.txt" 2>/dev/null || echo 'rename the project to "Goal: <short human name>"'
}

# goal_go_refusal <spec> — the text deliver.sh dies with when a registration states no go choice (JP, 2026-11-18: there is NO default).
# hooks/block-nonproject-goal.sh carries the same question; keep the two in step.
goal_go_refusal() {
  printf '%s\n' "refusing to register ${1:-the goal}: ask JP: go true or go false? Registering a goal needs his explicit choice and a session may never pick it:" \
    '  --go     go true: every ticket in the goal'"'"'s scope inherits agent-go (the goal'"'"'s tickets start on their own)' \
    '  --no-go  go false: no agent-go is given; each ticket needs its own agent-go from JP' \
    "Add the flag he chose: deliver.sh project:<owner>/<n> --go|--no-go [--priority <n>] [--now] [instructions...]. Legacy tooling only: GOAL_ALLOW_LEGACY_REGISTER=1."
}

# goal_name_for <spec> -> a human-readable name for a milestone / ticket goal ("benjis-ops-tool: Native 3.4", "benjis-ops-tool #1345: Title");
# empty (exit 1) when GitHub cannot say. The status page shows it instead of the raw spec.
goal_name_for() {
  local line repo kind ref short t
  line=$(goal_parse "$1" 2>/dev/null) || return 1
  IFS=$'\t' read -r repo kind ref <<< "$line"
  short="${repo#*/}"
  case "$kind" in
    t) t=$(gh api "repos/$repo/issues/$ref" --jq .title 2>/dev/null) || return 1; [ -n "$t" ] || return 1; printf '%s #%s: %s\n' "$short" "$ref" "$t" ;;
    ms) case "$ref" in
          *[!0-9]*) t="$ref" ;;
          *) t=$(gh api "repos/$repo/milestones/$ref" --jq .title 2>/dev/null) || return 1 ;;
        esac
        [ -n "$t" ] || return 1; printf '%s: %s\n' "$short" "$t" ;;
    msall) printf '%s: all milestones\n' "$short" ;;
    fb) printf '%s: staff feedback\n' "$short" ;;
    proj) t=$(_goal_proj_read "$ref" --meta 2>/dev/null | jq -r '.title // empty') || return 1; [ -n "$t" ] || return 1; goal_name_of_title "$t" ;;
    *) return 1 ;;
  esac
}

# goal_names_fill <registry json> — $PIPE/goalnames.json {goal id: name} for goals whose block has no title (v1 goals), looked up
# once and kept; at most 8 lookups per sync. Best effort: the status page falls back to the spec.
goal_names_fill() {
  local f="$PIPE/goalnames.json" cur rows id spec name n=0
  cur=$(cat "$f" 2>/dev/null); [ -n "$cur" ] || cur='{}'
  printf '%s' "$cur" | jq -e 'type == "object"' >/dev/null 2>&1 || cur='{}'
  rows=$(printf '%s' "$1" | jq -r --argjson have "$cur" '.[] | select(.spec != "" and ((.block.title? // "") == "") and ($have[.id] == null)) | "\(.id)\t\(.spec)"' 2>/dev/null) || return 0
  while IFS=$'\t' read -r id spec; do
    [ -n "$id" ] || continue
    [ "$n" -lt 8 ] || break
    n=$((n + 1))
    name=$(goal_name_for "$spec") || continue
    cur=$(printf '%s' "$cur" | jq -c --arg id "$id" --arg n "$name" '. + {($id): $n}')
  done <<< "$rows"
  [ "$n" -gt 0 ] || return 0
  mkdir -p "$PIPE" 2>/dev/null
  printf '%s\n' "$cur" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" || rm -f "$f.tmp"
}

# _goal_get_all <rest path> -> one JSON array, all pages (no --jq: it runs per page)
_goal_get_all() {
  local raw errf rc
  errf=$(mktemp "${TMPDIR:-/tmp}/goal-gh-err.XXXXXX") || errf=/dev/null
  raw=$(gh api --paginate "$1" 2>"$errf"); rc=$?
  if [ "$rc" -ne 0 ]; then
    # #567: say why (first line, tokens redacted, 200 chars) on stderr; the return code is unchanged
    echo "rc=$rc: $(head -1 "$errf" 2>/dev/null | sed -E -e 's/(gh[pousr]_|github_pat_)[A-Za-z0-9_]+/[redacted]/g' -e 's/([Bb]earer|[Tt]oken)[ =:]+[^ ]+/\1 [redacted]/g' | cut -c1-200)" >&2
    rm -f "$errf"; return 1
  fi
  rm -f "$errf"
  printf '%s' "$raw" | jq -s 'add // []'
}

# _goal_ms_number <repo> <number|exact title> -> milestone number
_goal_ms_number() {
  local all n
  case "$2" in ''|*[!0-9]*) ;; *) printf '%s\n' "$2"; return 0 ;; esac
  all=$(_goal_get_all "repos/$1/milestones?state=all&per_page=100") || { echo "cannot list milestones of $1" >&2; return 1; }
  n=$(printf '%s' "$all" | jq -r --arg t "$2" '[.[] | select(.title == $t) | .number] | if length == 1 then (.[0] | tostring) else empty end')
  [ -n "$n" ] || { echo "no single milestone titled '$2' in $1" >&2; return 1; }
  printf '%s\n' "$n"
}

# goal_id <spec> -> <owner>_<repo>-<kind>-<ref>, chars outside [A-Za-z0-9._-] replaced by _
goal_id() {
  local line repo kind ref
  line=$(goal_parse "$1") || return 1
  IFS=$'\t' read -r repo kind ref <<< "$line"
  [ "$kind" = ms ] && { ref=$(_goal_ms_number "$repo" "$ref") || return 1; }
  if [ "$kind" = label ]; then printf 'label-%s\n' "$ref" | sed 's/[^A-Za-z0-9._-]/_/g'; return 0; fi
  if [ "$kind" = proj ]; then printf 'proj-%s\n' "$ref" | sed 's/[^A-Za-z0-9._-]/_/g'; return 0; fi
  printf '%s-%s-%s\n' "$repo" "$kind" "$ref" | sed 's/[^A-Za-z0-9._-]/_/g'
}

# _goal_label_issues <repo> <label> [open|all] -> JSON array of the issues (no PRs) carrying the label, all pages (#319).
# REST only: repos/<r>/issues?labels=<label>&state=<open|all>, paginated. No GraphQL, no project scope.
_goal_label_issues() {
  local all
  all=$(_goal_get_all "repos/$1/issues?labels=$(_goal_uri "$2")&state=${3:-all}&per_page=100") || return 1
  printf '%s' "$all" | jq -c '[.[] | select(has("pull_request") | not)]'
}

# _goal_repos <id> [explicit csv] -> the repos of a label goal, one per line: the csv, else the local cache, else the registry block
_goal_repos() {
  local r
  if [ -n "${2:-}" ]; then printf '%s\n' "$2" | tr ',' '\n'; return 0; fi
  r=$(jq -r '(.repos // [])[]' "$PIPE/goal-$1.json" 2>/dev/null)
  if [ -z "$r" ]; then r=$(_goal_find "$1" 2>/dev/null | jq -r '(.block.repos // [])[]' 2>/dev/null); fi
  [ -n "$r" ] || return 1
  printf '%s\n' "$r"
}

# _goal_rest_slug <owner/repo> -> the canonical slug for REST paths (#548): a goal registered before a GitHub rename still
# names the old slug, and every call on it is a 301 plus a second request. repo_canon caches (1h); falls back to the name given.
_goal_rest_slug() {
  local c
  c=$(repo_canon "$1" 2>/dev/null)
  printf '%s\n' "${c:-$1}"
}

# Scope row jq (#548): "<ref>\t<state>", plus "\t<labels csv>" with GOAL_SCOPE_LABELS=1, or with GOAL_SCOPE_FULL=1 (goal_eval)
# "\t<labels csv>\t<author>\t<start-gate refs csv>\t<state_reason>\t<milestone state|title>" so _goal_ticket_eval needs no
# issue read. Empty fields travel as "-" (a tab is IFS whitespace: an empty field would shift the columns). Callers pass
# --arg r, --argjson l and --argjson full.
_GOAL_ROW_JQ='def lb: [.labels[].name] | join(",");
  def nz: if . == "" then "-" else . end;
  def gates: [(.body // "") | scan("Depends on ([A-Za-z0-9._/-]*#[0-9]+) for starting work") | .[0]] | join(",");
  def ms: if .milestone == null then "-" else "\(.milestone.state // "")|\(.milestone.title // "" | gsub("[\t\n\r]"; " "))" end;
  def row: "\($r)#\(.number)\t\(.state)" + (if $full == 1 then "\t\(lb | nz)\t\(.user.login // "" | nz)\t\(gates | nz)\t\(.state_reason // "" | nz)\t\(ms)" elif $l == 1 then "\t" + lb else "" end);'

_goal_ms_rows() {  # <repo> <milestone number> [name for the ref] -> owner/repo#N<TAB>state, issues only
  local all
  all=$(_goal_get_all "repos/$1/issues?milestone=$2&state=all&per_page=100") || return 1
  printf '%s' "$all" | jq -r --arg r "${3:-$1}" --argjson l "${GOAL_SCOPE_LABELS:-0}" --argjson full "${GOAL_SCOPE_FULL:-0}" "$_GOAL_ROW_JQ"'
    .[] | select(has("pull_request") | not) | row'
}

# _goal_fb_err <repo> <what> — a failed feedback-scope read (#517), logged with release, host and route; the caller then
# fails closed (the scope is unreadable, never empty). Repo slugs, goal ids and issue numbers only: no tokens, no ticket text.
_goal_fb_err() {
  local m
  m="[goal] error: cannot read the feedback scope of $1: $2 (release=$(goal_release) host=${HOST:-$(pipeline_host 2>/dev/null)} route=goal-fb-scope)"
  if type slog >/dev/null 2>&1; then slog "$m"; else echo "$m" >&2; fi
}

# _goal_proj_err <owner/number or spec> <why> — an error on a project goal's path (#736: unreadable project, missing token scope, overlap
# refusal), logged with release, environment and route and recorded as an error event (the same capture path as the other goal
# errors). The caller then fails closed. Owner, number and gh's redacted first line only: no token, no ticket text.
_goal_proj_err() {
  local m rel env
  rel=$(goal_release); env=${HOST:-$(pipeline_host 2>/dev/null)}
  m="[goal] error: project goal $1: $2 (release=$rel environment=$env route=goal-project-scope)"
  if type slog >/dev/null 2>&1; then slog "$m"; else echo "$m" >&2; fi
  type pipeline_event >/dev/null 2>&1 && pipeline_event error --arg level error --arg route goal-project-scope --arg release "$rel" --arg environment "$env" \
    --arg message "project goal $1: $2" || true
}

# A project goal whose scope cannot be read is SKIPPED, never a blocker (JP, 2026-11-19): the read failure leaves a marker
# $PIPE/goal-proj-err-<owner>_<number> ("<epoch>\t<one line reason>"), the queue computation (_goal_queue_jq) leaves that goal out of the slot
# and the candidate choice for GOAL_SCOPE_ERR_SECS (default 600) and every other goal goes on in the same priority order; a good read clears it.
_goal_scope_err_file() { printf '%s/goal-proj-err-%s_%s' "$PIPE" "$(printf '%s' "${1%%/*}" | tr '[:upper:]' '[:lower:]')" "${1##*/}"; }
_goal_scope_err_set() {   # <owner/number> <reason>: one line, no tab, capped
  mkdir -p "$PIPE" 2>/dev/null
  printf '%s\t%s\n' "$(date +%s)" "$(printf '%s' "$2" | tr '\t\r\n' '   ' | cut -c1-160)" > "$(_goal_scope_err_file "$1")" 2>/dev/null || true
}
_goal_scope_err_clear() { rm -f "$(_goal_scope_err_file "$1")" 2>/dev/null || true; }
# _goal_errored_json -> [{key: "<owner lowercase>_<number>", why}] of the project scopes whose last read failed less than GOAL_SCOPE_ERR_SECS ago
_goal_errored_json() {
  local f ts why now ttl="${GOAL_SCOPE_ERR_SECS:-600}" rows=""
  case "$ttl" in ''|*[!0-9]*) ttl=600 ;; esac
  now=$(date +%s)
  for f in "$PIPE"/goal-proj-err-*; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r ts why < "$f" || true
    case "$ts" in ''|*[!0-9]*) continue ;; esac
    [ $((now - ts)) -le "$ttl" ] || continue
    rows="$rows$(printf '%s\n' "${f##*/goal-proj-err-}")"$'\t'"$why"$'\n'
  done
  printf '%s' "$rows" | jq -Rsc '[split("\n")[] | select(. != "") | split("\t") | {key: .[0], why: (.[1] // "")}]' 2>/dev/null || echo '[]'
}

# _goal_proj_read <owner/number> [--meta] -> goal_project_read's JSON (goal-project.sh); exit 1, logged, when it cannot be read.
# A failed `gh` call (the reader's reason starts "gh exit") is retried up to GOAL_PROJ_RETRIES (2) times, GOAL_PROJ_RETRY_SECS (2) apart, before
# anything is logged: a transient GitHub error must not mark the goal. A parse, closed or missing-project answer is final: no retry.
_goal_proj_read() {
  local out err why tries=0
  err=$(mktemp "${TMPDIR:-/tmp}/goal-proj-err.XXXXXX") || err=/dev/null
  while :; do
    if out=$(goal_project_read "${1%%/*}" "${1##*/}" "${2:-}" 2>"$err"); then
      # only a FULL read clears the marker: a --meta read (the goal's name, the start probe) sees the first item only, and a failure that only a
      # later page or a redacted item hits must not be wiped by it every sync
      rm -f "$err"; [ "${2:-}" = --meta ] || _goal_scope_err_clear "$1"; printf '%s\n' "$out"; return 0
    fi
    why=$(head -1 "$err" 2>/dev/null)
    case "$why" in "gh exit "*) [ "$tries" -lt "${GOAL_PROJ_RETRIES:-2}" ] || break; tries=$((tries + 1)); sleep "${GOAL_PROJ_RETRY_SECS:-2}" ;; *) break ;; esac
  done
  rm -f "$err"
  _goal_proj_err "$1" "cannot read the project scope: $why"
  _goal_scope_err_set "$1" "$why"
  return 1
}

# _goal_same_repo <a> <b> -> exit 0 same repo, 1 different, 2 cannot tell. A goal registered before a GitHub rename still
# names the old slug (Benjis-Plants/scheduler is Benjis-Plants/benjis-ops-tool), so different slugs go through repo_canon.
_goal_same_repo() {
  local ca cb
  [ "$1" = "$2" ] && return 0
  ca=$(repo_canon "$1" 2>/dev/null); cb=$(repo_canon "$2" 2>/dev/null)
  { [ -n "$ca" ] && [ -n "$cb" ]; } || return 2
  [ "$ca" = "$cb" ] && return 0
  return 1
}

# _goal_fb_covered <repo> -> the numbers (one per line) of <repo>'s issues inside the scope of another live goal (#517),
# or held by a stopped one. Live = registry state queued, active, held or waiting_jp: the set deliver.sh's check_overlap
# treats as live. Stopped (#527): a stop never hands tickets back by itself; `deliver.sh stop` records the goal's open
# tickets in the block (`stopped_open`) and they stay out of the feedback scope until `deliver.sh release` (or a resume,
# or a new goal over them). A stop written before #527 has no `stopped_open` and holds nothing. Feedback goals are
# skipped: they yield to every other goal (and reading one from another would recurse). Exit 1, logged, on an unreadable
# registry, registry entry (any malformed field of a live or holding entry, #527), stored spec, repo name, hold or scope:
# the feedback scope is unreadable, never wider. The registry is read in full (`all`): a hold outlives GOAL_RECENT_DAYS.
_goal_fb_covered() {
  local repo=$1 reg regrows o_issue o_id o_spec o_st o_repos o_hold o_repo o_kind r rc keep rows row ref
  reg=$(_goal_registry_json all) || { _goal_fb_err "$repo" "the goal registry $GOAL_REGISTRY_REPO is unreadable"; return 1; }
  # #527: parse first and fail on a jq error. Fed straight into the loop (done <<< "$(jq …)") a malformed field, e.g. a
  # string block.repos, made jq exit non-zero with no rows: zero iterations, return 0, nothing covered — the fail-open.
  # Only live and holding entries are parsed field by field, so a malformed delivered goal cannot wedge the feedback goal.
  regrows=$(printf '%s' "$reg" | jq -r 'def f: if . == null or . == "" then "-" else tostring end;
    def live: (.st == "queued" or .st == "active" or .st == "held" or .st == "waiting_jp");
    def hold: if .st != "stopped" then "-"
              else (.block.stopped_open? // null)
                   | if . == null then "-"
                     elif type == "array" then (if length == 0 then "none" else (map(if type == "string" then . else error("hold entry") end) | join(",")) end)
                     elif . == "unreadable" then "unreadable"
                     else error("stopped_open") end end;
    .[] | (hold) as $h
    | "\(.issue | f)\t\(.id | f)\t\(.spec | f)\t\(.st | f)\t\(if live or ($h != "-" and $h != "none") then ((.block.repos? // []) | join(",") | f) else "-" end)\t\($h)"') \
    || { _goal_fb_err "$repo" "a registry entry of $GOAL_REGISTRY_REPO does not parse (malformed block field)"; return 1; }
  while IFS=$'\t' read -r o_issue o_id o_spec o_st o_repos o_hold; do
    [ -n "$o_issue" ] || continue
    case "$o_st" in
      queued|active|held|waiting_jp) ;;
      delivered) continue ;;
      stopped)
        case "$o_hold" in
          -|none) continue ;;   # stopped before #527, released, or nothing was open at the stop
          unreadable)
            # the stop could not read the goal's tickets: hold the goal's whole repo(s), never guess
            o_repo=""; o_kind=""; IFS=$'\t' read -r o_repo o_kind _ <<< "$(goal_parse "$o_spec" 2>/dev/null || true)"
            if [ "$o_kind" = label ] || [ "$o_kind" = proj ]; then keep=$o_repos; else keep=$o_repo; fi
            case "$keep" in ''|-) _goal_fb_err "$repo" "stopped goal $o_id (#$o_issue) holds unlisted tickets in unknown repos"; return 1 ;; esac
            for r in $(printf '%s' "$keep" | tr ',' ' '); do
              rc=0; _goal_same_repo "$r" "$repo" || rc=$?
              if [ "$rc" != 1 ]; then
                _goal_fb_err "$repo" "stopped goal $o_id (#$o_issue) holds tickets the stop could not list; run deliver.sh release $o_id once they may go back"
                return 1
              fi
            done
            continue ;;
        esac
        for ref in $(printf '%s' "$o_hold" | tr ',' ' '); do
          case "$ref" in */*#[0-9]*) ;; *) _goal_fb_err "$repo" "stopped goal $o_id (#$o_issue) holds a malformed ticket ref"; return 1 ;; esac
          rc=0; _goal_same_repo "${ref%%#*}" "$repo" || rc=$?
          case "$rc" in
            0) printf '%s\n' "${ref##*#}" ;;
            1) ;;
            *) _goal_fb_err "$repo" "cannot resolve the repo name ${ref%%#*} held by stopped goal $o_id"; return 1 ;;
          esac
        done
        continue ;;
      *) _goal_fb_err "$repo" "registry entry #$o_issue ($o_id) is $o_st"; return 1 ;;
    esac
    o_repo=""; o_kind=""
    IFS=$'\t' read -r o_repo o_kind _ <<< "$(goal_parse "$o_spec" 2>/dev/null || true)"
    [ -n "$o_kind" ] || { _goal_fb_err "$repo" "the stored spec of live goal $o_id (#$o_issue) does not parse"; return 1; }
    [ "$o_kind" != fb ] || continue
    keep=""
    if [ "$o_kind" = proj ]; then
      # #736: a project goal covers the items it holds, in any repo: read them and keep the ones of this repo
      if ! rows=$(_goal_scope_rows "$o_spec" "$o_id"); then
        # a host whose token cannot read the project (no project scope) still rules the goal out when none of its recorded repos is this one
        [ "$o_repos" != "-" ] || { _goal_fb_err "$repo" "the scope of live goal $o_id is unreadable"; return 1; }
        keep=""
        for r in $(printf '%s' "$o_repos" | tr ',' ' '); do
          rc=0; _goal_same_repo "$r" "$repo" || rc=$?
          [ "$rc" = 1 ] || keep=$r
        done
        [ -z "$keep" ] || { _goal_fb_err "$repo" "the scope of live goal $o_id is unreadable"; return 1; }
        continue
      fi
      while IFS=$'\t' read -r row _; do
        [ -n "$row" ] || continue
        rc=0; _goal_same_repo "${row%%#*}" "$repo" || rc=$?
        case "$rc" in
          0) printf '%s\n' "${row##*#}" ;;
          1) ;;
          *) _goal_fb_err "$repo" "cannot resolve the repo name ${row%%#*} of live goal $o_id"; return 1 ;;
        esac
      done <<< "$rows"
      continue
    fi
    if [ "$o_kind" = label ]; then
      [ "$o_repos" != "-" ] || { _goal_fb_err "$repo" "live label goal $o_id (#$o_issue) names no repos"; return 1; }
      for r in $(printf '%s' "$o_repos" | tr ',' ' '); do
        rc=0; _goal_same_repo "$r" "$repo" || rc=$?
        case "$rc" in
          0) keep="${keep:+$keep,}$r" ;;
          1) ;;
          *) _goal_fb_err "$repo" "cannot resolve the repo name $r of live goal $o_id"; return 1 ;;
        esac
      done
      [ -n "$keep" ] || continue
      rows=$(_goal_scope_rows "$o_spec" "$o_id" "$keep") || { _goal_fb_err "$repo" "the scope of live goal $o_id is unreadable"; return 1; }
    else
      rc=0; _goal_same_repo "$o_repo" "$repo" || rc=$?
      case "$rc" in
        0) ;;
        1) continue ;;
        *) _goal_fb_err "$repo" "cannot resolve the repo name $o_repo of live goal $o_id"; return 1 ;;
      esac
      rows=$(_goal_scope_rows "$o_spec" "$o_id") || { _goal_fb_err "$repo" "the scope of live goal $o_id is unreadable"; return 1; }
    fi
    while IFS=$'\t' read -r row _; do
      [ -n "$row" ] || continue
      printf '%s\n' "${row##*#}"
    done <<< "$rows"
  done <<< "$regrows"
  return 0
}

# _goal_scope_rows <spec> [id] [repos csv] -> owner/repo#N<TAB>open|closed, one set of live REST calls.
# With the id of an already-registered milestone goal, scope by the number in the id (ms-<n>): the title is only
# resolved at register time, so a milestone renamed at ship does not break resume, brief or the overlap guard.
_goal_scope_rows() {
  local line repo kind ref n ms one repos r js covered crepo cr
  line=$(goal_parse "$1") || return 1
  IFS=$'\t' read -r repo kind ref <<< "$line"
  [ "$kind" = proj ] || crepo=$(_goal_rest_slug "$repo")   # REST paths use the canonical slug; the rows keep the name the goal was registered with
  case "$kind" in
    label)
      repos=$(_goal_repos "${2:-}" "${3:-}") || { echo "cannot find the repos of label goal ${2:-$1}" >&2; return 1; }
      for r in $repos; do
        cr=$(_goal_rest_slug "$r")
        js=$(_goal_label_issues "$cr" "$ref" all) || return 1
        printf '%s' "$js" | jq -r --arg r "$r" --argjson l 0 --argjson full "${GOAL_SCOPE_FULL:-0}" "$_GOAL_ROW_JQ"'.[] | row'
      done ;;
    ms)
      case "${2:-}" in
        *-ms-[0-9]*) n="${2##*-ms-}"; case "$n" in *[!0-9]*) n="" ;; esac ;;
        *) n="" ;;
      esac
      [ -n "$n" ] || n=$(_goal_ms_number "$crepo" "$ref") || return 1
      _goal_ms_rows "$crepo" "$n" "$repo" ;;
    fb)
      # #472/#517: the repo's user-feedback tickets that no other live goal covers (any milestone: the product-manager gives
      # every ticket one, so the old milestone=none filter matched nothing); closed rows count as delivered
      covered=$(_goal_fb_covered "$repo") || return 1
      js=$(_goal_get_all "repos/$crepo/issues?labels=$(_goal_uri "${LABEL_FEEDBACK:-user-feedback}")&state=all&per_page=100") \
        || { _goal_fb_err "$repo" "the ${LABEL_FEEDBACK:-user-feedback} tickets are unreadable"; return 1; }
      printf '%s' "$js" | jq -r --arg r "$repo" --argjson l "${GOAL_SCOPE_LABELS:-0}" --argjson full "${GOAL_SCOPE_FULL:-0}" \
        --argjson cov "$(printf '%s\n' "$covered" | jq -Rsc 'split("\n") | map(select(. != "") | tonumber)')" \
        "$_GOAL_ROW_JQ"'.[] | select(has("pull_request") | not) | select(.number as $n | any($cov[]; . == $n) | not) | row' ;;
    proj)
      # #736: the project's issue items across any repos; Business-Intelligence is never part of a goal. One jq run per repo ($r is an --arg).
      js=$(_goal_proj_read "$ref") || return 1
      for r in $(printf '%s' "$js" | jq -r '[.issues[].repo] | unique[]'); do
        _goal_is_bi "$r" && continue
        printf '%s' "$js" | jq -r --arg r "$r" --argjson l "${GOAL_SCOPE_LABELS:-0}" --argjson full "${GOAL_SCOPE_FULL:-0}" "$_GOAL_ROW_JQ"'.issues[] | select(.repo == $r) | row'
      done ;;
    msall)
      ms=$(_goal_get_all "repos/$crepo/milestones?state=open&per_page=100") || return 1
      for n in $(printf '%s' "$ms" | jq -r '.[].number'); do _goal_ms_rows "$crepo" "$n" "$repo" || return 1; done ;;
    t)
      # only a 404 is an empty scope; any other failure (rate limit, 5xx, network) must not read as "no tickets"
      one=$(gh api "repos/$crepo/issues/$ref" 2>&1) || {
        case "$one" in *"HTTP 404"*|*"Not Found"*|*"HTTP 410"*|*"Gone"*) return 0 ;; *) return 1 ;; esac
      }
      printf '%s' "$one" | jq -r --arg r "$repo" --argjson l "${GOAL_SCOPE_LABELS:-0}" --argjson full "${GOAL_SCOPE_FULL:-0}" "$_GOAL_ROW_JQ"'select(has("pull_request") | not) | row' ;;
  esac
}

# goal_scope <spec> [id] -> one owner/repo#N per line (issues only, open and closed), read live every call
goal_scope() { local r; r=$(_goal_scope_rows "$@") || return 1; [ -z "$r" ] || printf '%s\n' "$r" | cut -f1; }

# _goal_registry_json [all] -> JSON array of registry goals: open ones plus those closed within GOAL_RECENT_DAYS
# (`all`: every closed one). state: queued | active | held | waiting_jp | stopped | delivered.
# Per-issue mapping shared by _goal_registry_json and register (#292): one issue -> goal object (empty for an unreadable closed one).
_GOAL_ISSUE_JQ='def goal_of: . as $i
          | ([try (($i.body // "") | capture("```json\\n(?<j>[^\\n]*)\\n```") | .j | fromjson) catch null] | .[0]) as $b
          | ([$i.labels[].name]) as $l
          | (($i.title // "") | gsub("^\\s*(Goal:\\s*)+";"") | gsub("\\s+$";"")) as $n
          | if $b == null then
              (select($i.state == "open")
               | {issue: $i.number, id: "registry-issue-\($i.number)", spec: "", host: "", instructions: "",
                  state: $i.state, closed_at: $i.closed_at, block: null, st: "unreadable"})
            else
            {issue: $i.number, id: $b.id, spec: ($b.spec // (if ($b.label // "") != "" then "label:\($b.label)" else "" end)), host: ($b.host // ""), instructions: ($b.instructions // ""),
             name: (if $n == ($b.spec // "") or $n == ($b.id // "") then "" else $n end),
             state: $i.state, closed_at: $i.closed_at, block: $b,
             st: (if $i.state == "closed" then (if ($l | index("goal-stopped")) then "stopped" else "delivered" end)
                  elif ($l | index("goal-stopped")) then "stopped"
                  elif ($l | index("goal-held")) then "held"
                  elif ($l | index("goal-waiting-jp")) then "waiting_jp"
                  elif ($l | index("goal-queued")) then "queued"
                  else "active" end)}
            end;'

# _goal_issue_to_goal — one registry issue JSON on stdin -> its goal JSON on stdout
_goal_issue_to_goal() { jq -c "$_GOAL_ISSUE_JQ goal_of"; }

_goal_registry_json() {
  local open closed cut since=""
  cut=$(jq -nr --argjson d "$GOAL_RECENT_DAYS" '(now - $d * 86400) | strftime("%Y-%m-%dT%H:%M:%SZ")')
  open=$(_goal_get_all "repos/$GOAL_REGISTRY_REPO/issues?labels=delivery-goal&state=open&per_page=100") || return 1
  if [ "${1:-}" = all ]; then cut="0000"; else since="&since=$cut"; fi
  closed=$(_goal_get_all "repos/$GOAL_REGISTRY_REPO/issues?labels=delivery-goal&state=closed&per_page=100$since") || return 1
  printf '%s\n%s\n' "$open" "$closed" | jq -sc --arg cut "$cut" "$_GOAL_ISSUE_JQ"'
    (.[0] + .[1])
    | map(select(has("pull_request") | not)
          | select(any(.labels[]; .name == "delivery-goal"))
          | select(.state == "open" or (.closed_at != null and .closed_at >= $cut)))
    | map(goal_of)'
}

# goal_registry_list -> <registry issue number>\t<id>\t<state>
goal_registry_list() {
  local j
  j=$(_goal_registry_json) || return 1
  printf '%s' "$j" | jq -r '.[] | "\(.issue)\t\(.id)\t\(.st)"'
}

# _goal_find <id> -> one registry goal JSON: the open issue with that id, else the newest closed one; exit 1 if none
_goal_find() {
  local j g
  j=$(_goal_registry_json all) || return 1
  # #792: an old-name id and its current-name twin are one goal; the open entry wins, an exact id wins among equals
  g=$(printf '%s' "$j" | jq -c --arg id "$1" --argjson p "$(_goal_id_alias_pairs)" "$_GOAL_ID_CUR_JQ"'
    [.[] | select((.id | cur) == ($id | cur))]
    | ((map(select(.state == "open")) | (map(select(.id == $id)) | first) // first) // (sort_by(.issue) | last) // empty)')
  [ -n "$g" ] || return 1
  printf '%s\n' "$g"
}

# _goal_resolve <spec|id> -> id
_goal_resolve() {
  if goal_parse "$1" >/dev/null 2>&1; then goal_id "$1"; else printf '%s\n' "$1"; fi
}

# _goal_checkout <owner/repo> -> the DISPATCH_REPOS checkout path (~ expanded); exit 1 if not dispatched
_goal_checkout() {
  local entry p c
  for entry in ${DISPATCH_REPOS[@]+"${DISPATCH_REPOS[@]}"}; do
    if [ "${entry%%:*}" = "$1" ]; then p="${entry#*:}"; printf '%s\n' "${p/#\~/$HOME}"; return 0; fi
  done
  # a goal written before a GitHub rename still names the old slug: match through the canonical name
  c=$(repo_canon "$1" 2>/dev/null)
  if [ -n "$c" ] && [ "$c" != "$1" ]; then
    for entry in ${DISPATCH_REPOS[@]+"${DISPATCH_REPOS[@]}"}; do
      if [ "${entry%%:*}" = "$c" ]; then p="${entry#*:}"; printf '%s\n' "${p/#\~/$HOME}"; return 0; fi
    done
  fi
  return 1
}

_goal_have_marker_re() { type marker_re >/dev/null 2>&1 || . "$_GOAL_LIB_DIR/../../hooks/pipeline-markers.sh" 2>/dev/null || . "$HOME/.claude/hooks/pipeline-markers.sh"; }

# _goal_primary_repo <goal json> -> the repo whose checkout hosts the lead (a label goal: the first of its repos that is not
# direct-route (#632) — a goal spanning jpmoya/claude-agents and app repos runs from an app repo; else its first repo)
_goal_primary_repo() {
  local spec line r first=""
  spec=$(printf '%s' "$1" | jq -r .spec)
  line=$(goal_parse "$spec") || return 1
  case "$(printf '%s' "$line" | cut -f2)" in label|proj)   # #736: a project goal's repos are derived from its items, stored in the block like a label goal's
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      [ -n "$first" ] || first=$r
      direct_route_repo "$r" || { printf '%s\n' "$r"; return 0; }
    done <<< "$(printf '%s' "$1" | jq -r '(.block.repos // [])[]')"
    printf '%s\n' "$first" ;;
  *) printf '%s' "$line" | cut -f1 ;; esac
}

# goal_brief <id> [goal-json] [scope file] -> the delivery-lead launch prompt, generated from live registry + ticket state
# (never the cache). With a scope file, the open refs the brief hands the lead are written there, one per line (#527).
goal_brief() {
  local id="$1" g spec instr repo checkout rows row ref st n owner_repo cm last proj ia direct
  if [ $# -ge 2 ] && [ -n "$2" ]; then g=$2; else g=$(_goal_find "$id") || { echo "goal $id not found in the registry" >&2; return 1; }; fi
  spec=$(printf '%s' "$g" | jq -r .spec); instr=$(printf '%s' "$g" | jq -r .instructions)
  repo=$(_goal_primary_repo "$g")
  checkout=$(_goal_checkout "$repo") || checkout="(not in DISPATCH_REPOS)"
  rows=$(_goal_scope_rows "$spec" "$id") || { echo "cannot read the scope of $spec" >&2; return 1; }
  if [ -n "${3:-}" ]; then printf '%s\n' "$rows" | awk -F'\t' '$2 == "open" { print $1 }' > "$3" || return 1; fi
  _goal_have_marker_re
  printf 'You are the delivery lead for goal %s.\n' "$id"
  printf 'Goal: %s\nGoal id: %s\n' "$spec" "$id"
  printf 'Checkout: %s\n' "$checkout"
  if [ "$(goal_parse "$spec" | cut -f2)" = label ]; then
    printf 'Cross-repo goal: tickets carry the label "%s" in %s\n' "$(printf '%s' "$g" | jq -r '.block.label')" "$(printf '%s' "$g" | jq -r '(.block.repos // []) | join(", ")')"
  fi
  if [ "$(goal_parse "$spec" | cut -f2)" = proj ]; then
    printf 'GitHub Project (this goal'"'"'s scope): %s\n' "$(printf '%s' "$g" | jq -r '.block.scope_project.url // empty')"
    printf '  Scope is the issue items of that project, open and closed, in any repo (draft and pull-request items are ignored). A ticket is in the goal when it is an item of the project, so a new ticket joins by being added to it. Never edit the project'"'"'s Status, title or items and never create another project.\n'
  fi
  if [ "$(goal_parse "$spec" | cut -f2)" = fb ]; then
    printf 'Standing staff-feedback goal: scope is the open tickets of %s labelled %s that no other live goal covers (for a ticket another live goal covers, that other lead owns it) and no stopped goal holds (JP stopped that work: leave those tickets alone until he releases them). The scope is re-read while you run: if another goal takes a ticket over, the supervisor ends this cycle and the next brief leaves it out. Your job is to clear their TECHNICAL blocks yourself (full disk, failed or flaky CI, a merged change whose deploy is unconfirmed, a malformed or missing delegated decision: post a valid DECISION with its Resolves line, then relaunch) and to surface to JP only product/business calls and JP-only items. Never add agent-go or change the tickets'"'"' labels, milestones or routing: intake and the product-manager own those, and the supervisor already dispatches these tickets. One exception: when an in-scope ticket is blocked on an open ticket that no live goal covers and no stopped goal holds, that ticket is yours only if it already carries agent-go; add the user-feedback label to it (no other change) and handle its BLOCKEDs like any in-scope ticket. A blocker still awaiting approval goes to JP through the existing needs-JP request. Never park the in-scope ticket needs_jp to ask JP to queue a blocker.\n' "$repo" "${LABEL_FEEDBACK:-user-feedback}"
  fi
  proj=$(printf '%s' "$g" | jq -r '.block.project? // empty | select(type == "object") | "\(.url) (owner \(.owner), number \(.number))"' 2>/dev/null)
  if [ -n "$proj" ]; then
    printf 'GitHub Project: %s\n' "$proj"
    printf '  This goal is bound to that project: read its ticket list from the project items (the project item list of that number and owner), and never work from or create another project. The supervisor sync sets each item'"'"'s Status on its own schedule — never edit Status yourself (claude-agents#466: a lead that does fights the sync and the board flaps between the two).\n'
    if [ "$(goal_parse "$spec" | cut -f2)" = fb ]; then
      # #527: the project sync only ever adds items, so a ticket another goal took over (or a stopped goal holds) stays on the board
      printf '  Staff-feedback goal: the Scope list below, not the project, is your ticket list. A project item missing from that list belongs to another goal or to a goal JP stopped: leave it alone.\n'
    fi
  fi
  printf 'Instructions: %s\n' "${instr:-(none)}"
  printf 'Your memory (read first, append to it): %s/goals/%s.md\n' "$LOGDIR" "$id"
  printf 'No dispatchable work this cycle: run `touch %s/goal-%s.idle` before ending the turn (headless only).\n' "$PIPE" "$id"
  printf '\nScope (live from GitHub):\n'
  direct=""
  while IFS=$'\t' read -r ref st; do
    [ -n "$ref" ] || continue
    # #632: a direct-route ticket is listed apart, never as work for the lead (no marker read either)
    if direct_route_repo "${ref%%#*}"; then direct="$direct$ref  $st"$'\n'; continue; fi
    last="-"
    if [ "$st" = open ]; then
      owner_repo="${ref%%#*}"; n="${ref##*#}"
      cm=$(_goal_get_all "repos/$owner_repo/issues/$n/comments?per_page=100" 2>/dev/null) || cm='[]'
      ia=$(gh api "repos/$owner_repo/issues/$n" --jq '.user.login // empty' 2>/dev/null </dev/null) || ia=""
      last=$(printf '%s' "$cm" | jq -r --arg ia "$ia" "{author: (if \$ia == \"\" then null else {login: \$ia} end), comments: .} | $(marker_last_jq)" 2>/dev/null) || last="?"
    fi
    printf '%s  %s  latest marker: %s\n' "$ref" "$st" "$last"
  done <<< "$rows"
  if [ -n "$direct" ]; then
    printf '\nDirect route — needs the interactive session (not your work: never dispatch, give agent-go to or relaunch these; list them under this heading in your report, ticket number + 3-5 word description each):\n%s' "$direct"
  fi
  if [ -s "$PIPE/goal-$id.notlive" ]; then
    printf '\nNOT LIVE ON PROD (all tickets are delivered but verify-shipped.sh fails; the goal cannot close until it exits 0 — merged to staging is not done): run skills/orchestrate/verify-shipped.sh <owner/repo> <PR#...> for the merged PRs of the tickets above; if the release bot has not shipped a change by its next cycle, build the promotion PR yourself and shepherd it to a green prod deploy. Last result:\n%s\n' "$(cat "$PIPE/goal-$id.notlive")"
  fi
  cat <<RULES

Rules:
- Run exactly one cycle, then end the turn. Never sleep, wait or schedule your own wakeup (#109: they die when the turn ends).
- Completion is decided by the supervisor from GitHub state, never by you. Never unload, create or edit launchd/cron/loop schedulers.
- JP-only items (a prod go, spending money, external communications, private-artefact access) park the ticket and are reported, never decided.
- Goals only run on repos listed in DISPATCH_REPOS; never act outside the scope above.
- A ticket in a direct-route repo (DIRECT_ROUTE_REPOS in config.sh, today jpmoya/claude-agents) is never dispatched, given agent-go or relaunched by you: the interactive session implements it with subagents, and launcher.sh refuses it. Report it under "Direct route — needs the interactive session".
RULES
}

# goal_kill <id> — SIGTERM the wrapper's direct children, then the wrapper (orchestrators the lead started survive)
goal_kill() {
  local pid
  pid=$(cat "$PIPE/goal-$1.pid" 2>/dev/null) || return 0
  [ -n "$pid" ] || return 0
  if kill -0 "$pid" 2>/dev/null; then
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  fi
  return 0
}

# goal_launch <id> [goal-json] — one detached cycle of $GOAL_AGENT in the repo's checkout; records .pid/.start/.launched-at
goal_launch() {
  local id="$1" g="${2:-}" repo checkout brief
  [ -n "$g" ] || g=$(_goal_find "$id") || { echo "goal $id not found in the registry" >&2; return 1; }
  repo=$(_goal_primary_repo "$g")
  if direct_route_repo "$repo"; then   # #632: nothing of the pipeline runs a direct-route repo, a lead included
    slog "[goal] $id: $repo is a direct-route repo — launch skipped (its changes are made by the interactive session, see CLAUDE.md)"
    return 1
  fi
  checkout=$(_goal_checkout "$repo") || { echo "$repo is not in DISPATCH_REPOS" >&2; return 1; }
  mkdir -p "$PIPE" "$LOGDIR/goals"
  rm -f "$PIPE/goal-$id.launch-scope" "$PIPE/goal-$id.yielded" "$PIPE/goal-$id.idle"
  # #527: a feedback lead's launch scope is kept so goal_fb_yield can end the cycle when another goal takes a ticket over
  if [ "$(goal_parse "$(printf '%s' "$g" | jq -r .spec)" 2>/dev/null | cut -f2)" = fb ]; then
    brief=$(goal_brief "$id" "$g" "$PIPE/goal-$id.launch-scope") || return 1
  else
    brief=$(goal_brief "$id" "$g") || return 1
  fi
  rm -f "$PIPE/goal-$id.exit"
  printf '\n===== [%s] LAUNCH goal=%s =====\n' "$(date -u +%FT%TZ)" "$id" >> "$PIPE/goal-$id.log"
  (
    cd "$checkout" || exit 1
    CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 nohup $SETSID bash -c '
      claude --dangerously-skip-permissions --agent "$1" -p "$2"
      echo $? > "$3"
    ' _ "$GOAL_AGENT" "$brief" "$PIPE/goal-$id.exit" >> "$PIPE/goal-$id.log" 2>&1 9>&- &
    echo $! > "$PIPE/goal-$id.pid"
  ) || return 1
  date -u +%FT%TZ > "$PIPE/goal-$id.start"; date -u +%FT%TZ > "$PIPE/goal-$id.launched-at"
}

# goal_stop_hold <spec> <id> (#527) -> the JSON `deliver.sh stop` records as the block's `stopped_open`: the goal's open
# tickets (["owner/repo#N", ...]), or "unreadable" when its scope cannot be read (the feedback goal on that repo then
# fails closed until `deliver.sh release`): a stop is never blocked by a failed read, and never hands tickets back.
goal_stop_hold() {
  local rows
  # one retry: an "unreadable" hold wedges the feedback goal on that repo until a release, so a transient error must not cause it
  if rows=$(_goal_scope_rows "$1" "$2" 2>/dev/null) || { sleep "${GOAL_STOP_HOLD_RETRY_SECS:-3}"; rows=$(_goal_scope_rows "$1" "$2" 2>/dev/null); }; then
    printf '%s\n' "$rows" | awk -F'\t' '$2 == "open" { print $1 }' | jq -Rsc 'split("\n") | map(select(. != ""))'
  else
    printf '"unreadable"\n'
  fi
}

# goal_fb_yield <id> [scope refs, one per line] (#527) — a running feedback lead whose cycle was launched with an open
# ticket that has since left the feedback scope (another goal registered or resumed over it) is ended now: a .yielded
# marker, then goal_kill. goal_tick_one relaunches it at once with a fresh brief and counts neither a crash nor a launch
# failure. Without refs the scope is read here. Exit 1 only when that read fails (the caller logs; the next sync retries).
goal_fb_yield() {
  local id=$1 refs="${2:-}" spec pid cur left
  [ -s "$PIPE/goal-$id.launch-scope" ] || return 0   # only a feedback lead's launch records one
  pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null)
  { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || return 0
  if [ $# -lt 2 ]; then
    spec=$(jq -r '.spec // empty' "$PIPE/goal-$id.json" 2>/dev/null)
    refs=$(_goal_scope_rows "$spec" "$id") || return 1
  fi
  cur=$(mktemp "${TMPDIR:-/tmp}/goal-fbscope.XXXXXX") || return 1
  printf '%s\n' "$refs" | cut -f1 | sed '/^$/d' > "$cur"
  left=$(grep -vxF -f "$cur" "$PIPE/goal-$id.launch-scope" 2>/dev/null; true)
  [ -s "$cur" ] || left=$(cat "$PIPE/goal-$id.launch-scope")   # an empty pattern file matches nothing on some greps
  rm -f "$cur"
  [ -n "$left" ] || return 0
  printf '%s\n' "$left" > "$PIPE/goal-$id.yielded"
  goal_kill "$id"
  slog "[goal] $id yielded $(printf '%s' "$left" | tr '\n' ' ')to another goal: cycle ended, relaunching with a fresh brief"
  return 0
}

# goal_milestone_approved <owner/repo> <milestone number> (#314) — is this milestone the scope of a registered, live goal
# whose registry block records `go:true` (set by `deliver.sh register`, #410)? Prints the registry issue URL and returns 0 when so;
# returns 1 when not (no goal / goal without approval / other scope / goal closed); returns 2 when the registry cannot be read
# (fail closed). Refusals (1 with a goal present but unapproved, and 2) emit a `slog` line with repo, milestone and reason.
goal_milestone_approved() {
  local repo="${1:-}" ms="${2:-}" open url rid why
  if [ -z "$repo" ] || [ -z "$ms" ]; then
    slog "goal_milestone_approved: repo=$repo milestone=$ms reason=missing-argument"; return 2
  fi
  open=$(_goal_get_all "repos/$GOAL_REGISTRY_REPO/issues?labels=delivery-goal&state=open&per_page=100") || {
    slog "goal_milestone_approved: repo=$repo milestone=$ms reason=registry-unreadable (fail closed)"; return 2; }
  # open registry issues whose spec covers this milestone: "repo:milestone:<n>" (spec or id ms-<n>) or "repo:milestones:all"
  url=$(printf '%s' "$open" | jq -r --arg repo "$repo" --arg ms "$ms" "$_GOAL_ISSUE_JQ"'
    def covers: .spec == "\($repo):milestone:\($ms)" or .spec == "\($repo):milestones:all"
                or ((.spec | startswith("\($repo):milestone:")) and (.id | endswith("-ms-\($ms)")));
    [.[] | select(has("pull_request") | not) | . as $i | goal_of | select(.st != "unreadable" and covers)
      | {n: .issue, appr: ((.block.go // false) == true)}]
    | (map(select(.appr)) | first // null) as $a | (first // null) as $f
    | if $a then "yes\t\($a.n)" elif $f then "no\t\($f.n)" else "none\t" end') || {
    slog "goal_milestone_approved: repo=$repo milestone=$ms reason=registry-unparseable (fail closed)"; return 2; }
  case "$url" in
    yes*) rid="${url#*$'\t'}"; printf 'https://github.com/%s/issues/%s\n' "$GOAL_REGISTRY_REPO" "$rid"
          return 0 ;;
    no*)  why="goal-not-approved (registry issue ${url#*$'\t'} has no go:true in its block)" ;;
    *)    why="no-open-goal-covers-milestone" ;;
  esac
  slog "goal_milestone_approved: repo=$repo milestone=$ms reason=$why"
  return 1
}

# ---- supervisor goal step (#195) ------------------------------------------------------------------------------
# Everything from here down runs from supervisor.sh only: it relies on slog, report_status_async, power_ok, to_epoch,
# file_mtime, latest_marker, terminal_kind and $HOST defined there. REST (`gh api`) for every read of ours, like above.

# _goal_ticket_eval <owner/repo> <issue> -> "<delivered|waiting_jp|active>\t<issue state>\t<latest marker first line>\t<reason>"
# _goal_closed_eval <repo> <n> <state_reason> -> "class<TAB>CLOSED<TAB>-<TAB>why" for a CLOSED ticket (#619; the one copy of #557's rule).
# completed / unknown reason: delivered. not_planned: the newest pipeline closing comment (PM/developer REJECTED with a closing
# Reason:, [intake] DUPLICATE|NOISE, [delivery-lead or its legacy alias] DECISION|JP CONFIRMED) means the pipeline decided it, so it
# counts as done ("closed, not planned — decided by <agent>"); none of those, or a failed comments read (goal_err), stays
# waiting_jp for JP (#557). Only a not_planned row costs a comments read.
_goal_closed_eval() {
  local repo="$1" n="$2" sr="$3" slug all_c who errf
  if [ "$sr" != not_planned ]; then printf 'delivered\tCLOSED\t-\t-\n'; return 0; fi
  slug=$(_goal_rest_slug "$repo")
  errf="${TMPDIR:-/tmp}/goal-cc.$$"
  if all_c=$(_goal_get_all "repos/$slug/issues/$n/comments?per_page=100" 2>"$errf"); then
    who=$(printf '%s' "$all_c" | jq -r '
      [.[] | (.body // "" | split("\n")) as $l | ($l[0] // "" | rtrimstr("\r")) as $f | ($l[1] // "" | rtrimstr("\r")) as $r
        | ($f | capture("^\\*\\*\\[(?<a>[a-z-]+)\\] (?<m>[A-Z ]+)") // empty) as $c
        | select(
            (($c.a == "product-manager" or $c.a == "fullstack-developer") and ($c.m | test("^REJECTED"))
               and ($r | test("^Reason: (not-a-bug|cannot-reproduce|duplicate of #[0-9]+)")))
            or ($c.a == "intake" and ($c.m | test("^(DUPLICATE|NOISE)")))
            or (($c.a == "delivery-lead" or ($c.a != "product-manager" and ($c.a | test("^project-m")))) and ($c.m | test("^(DECISION|JP CONFIRMED)"))))
        | $c.a] | last // empty' 2>/dev/null) || who=""
  else
    goal_err "cannot evaluate $repo#$n: comments read failed $(head -1 "$errf" 2>/dev/null)"
    who=""
  fi
  rm -f "$errf"
  if [ -n "$who" ]; then printf 'delivered\tCLOSED\t-\tclosed, not planned — decided by %s\n' "$who"
  else printf 'waiting_jp\tCLOSED\t-\tclosed without shipping (not planned) — check it before the goal can finish\n'; fi
}

# #548: one comments fetch per open ticket, shared by latest_marker, the BLOCKED check and the #456 block. State, labels,
# author, start-gate refs, state_reason and milestone come from the scope row when the caller has it (args 3-8, as goal_eval
# passes them); only a
# caller without a row (goal_ticket_state) pays one REST issue read. Exit 1 when a read fails (a failed read is never "delivered").
#
# A deployer merge to `staging` is not delivery (ops tool / sales tool: production ships later, by the release bot or JP's
# promotion). The deployer writes `**[deployer] DEPLOYED**` for an ordinary staging merge ("- PR #N merged to staging", last
# line "Production deploy pending ..." or "Route: direct ...") and `DEPLOYED TO STAGING` only in post-merge mode, so the body,
# not the first line, says where it landed. Such a ticket stays open until the release ships it (close-shipped-issues.sh) and
# counts as delivered only once the GitHub issue itself is CLOSED (JP: "close all tickets in a goal before closing that
# goal" — never delivered on an open issue, even after its milestone ships as a closed vX.Y.Z). Until then it is
# waiting_jp: the goal parks (no lead cycles) and is re-checked every sync. A non-blocking park (direct-route release, or
# shipped-but-not-yet-closed) has a reason ending "(nothing needed from you)" and its card asks nothing of JP.
# A `DEPLOYED` that says "merged to main" (claude-agents, main-only repos) or names no branch is delivered, as before.
_goal_ticket_eval() {
  local repo="$1" n="$2" info st labels author gates sr ms slug checkout m first mk tk l2 cls="active" why="-" all_c dbody staged=0
  slug=$(_goal_rest_slug "$repo")
  if [ -n "${6:-}" ]; then
    st=$(printf '%s' "$3" | tr '[:lower:]' '[:upper:]')
    labels=$4; [ "$labels" != "-" ] || labels=""; labels=${labels//,/ }
    author=$5; [ "$author" != "-" ] || author=""
    gates=$6; [ "$gates" != "-" ] || gates=""; gates=${gates//,/$'\n'}
    sr=${7:-}; [ "$sr" != "-" ] || sr=""
    ms=${8:-?}
  else
    info=$(gh api "repos/$slug/issues/$n" 2>/dev/null) || return 1
    st=$(printf '%s' "$info" | jq -r '(.state // empty) | ascii_upcase') || return 1
    labels=$(printf '%s' "$info" | jq -r '[.labels[].name] | join(" ")')
    author=$(printf '%s' "$info" | jq -r '.user.login // empty')
    gates=$(printf '%s' "$info" | jq -r '.body // ""' | grep -oE 'Depends on [A-Za-z0-9._/-]*#[0-9]+ for starting work' | sed -E 's/^Depends on ([^ ]+) for starting work$/\1/')
    sr=$(printf '%s' "$info" | jq -r '.state_reason // ""')
    ms=$(printf '%s' "$info" | jq -r 'if .milestone == null then "-" else "\(.milestone.state // "")|\(.milestone.title // "")" end')
  fi
  [ -n "$st" ] || return 1
  if [ "$st" = CLOSED ]; then
    # #557: same rule as goal_eval — closed "not planned" never shipped, so it is not "delivered" on its own.
    _goal_closed_eval "$repo" "$n" "$sr"
    return 0
  fi
  checkout=$(_goal_checkout "$repo") || { goal_err "cannot evaluate $repo#$n: repo not in DISPATCH_REPOS on this host"; return 1; }
  all_c=$(_goal_get_all "repos/$slug/issues/$n/comments?per_page=100" 2>"${TMPDIR:-/tmp}/goal-c.$$") || { goal_err "cannot evaluate $repo#$n: comments read failed $(head -1 "${TMPDIR:-/tmp}/goal-c.$$" 2>/dev/null)"; rm -f "${TMPDIR:-/tmp}/goal-c.$$"; return 1; }
  rm -f "${TMPDIR:-/tmp}/goal-c.$$"
  m=$(latest_marker "$checkout" "$n" "$all_c" "$author")
  [ "$m" != "?" ] || { goal_err "cannot evaluate $repo#$n: latest_marker read failed"; return 1; }
  first=${m%%$'\n'*}; first=${first%$'\r'}
  first=$(printf '%s' "$first" | tr '\t' ' ')
  mk=${first%%\*\*}
  if [[ "$mk" =~ \]\ DEPLOYED(\ TO\ STAGING)?$ ]]; then
    dbody=$(printf '%s' "$all_c" \
      | jq -r --arg f "$first" '[.[] | select((.body | split("\n")[0] | rtrimstr("\r")) == $f)] | last | .body // ""' 2>/dev/null) || dbody=""
    if [[ "$mk" =~ TO\ STAGING$ ]] || printf '%s\n' "$dbody" | grep -qiE 'merged to `?staging`?([^a-z]|$)'; then
      staged=1
      if [ "$ms" = "?" ]; then   # a scope row without the milestone field: one issue read, only for a staging-merged ticket
        ms=$(gh api "repos/$slug/issues/$n" --jq 'if .milestone == null then "-" else "\(.milestone.state // "")|\(.milestone.title // "")" end' 2>/dev/null) || return 1
      fi
      if [[ "$ms" =~ ^closed\|v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        # st is always OPEN here (CLOSED returned at the top of this function): the release shipped but
        # close-shipped-issues.sh hasn't closed this issue yet. Never "delivered" on an open issue (JP's
        # "close all tickets in a goal before closing that goal" rule) — park it, non-blocking, until it is.
        cls=waiting_jp; why="shipped to production; the ticket will close on its own shortly (nothing needed from you)"
      elif printf '%s\n' "$dbody" | grep -qE '^[-* ]*Route: direct'; then
        cls=waiting_jp; why="on staging; the release bot ships it to production (nothing needed from you)"
      else
        cls=waiting_jp; why="landed on staging, waiting for your promotion"
      fi
    else
      cls=delivered
    fi
  elif [[ "$mk" =~ \]\ BLOCKED ]]; then
    l2=$(printf '%s' "$all_c" \
      | jq -r --arg f "$first" '[.[] | select((.body | split("\n")[0] | rtrimstr("\r")) == $f)] | last | .body | split("\n")[1] // "" | rtrimstr("\r")' 2>/dev/null) || l2=""
    # #621: same prefix rule as supervisor.sh blocked_class_of (^Blocked on: <class>( |$)) — "needs_jp — <reason>" counts
    if [[ "$l2" =~ ^Blocked\ on:\ needs_jp(\ |$) ]]; then cls=waiting_jp; why="blocked on a decision only you can make"; fi
  else
    tk=$(terminal_kind "$first" "$n" "" "$checkout")
    case "$tk" in
      done) cls=delivered ;;
      gate)
        cls=waiting_jp
        case "$mk" in
          *"MOCKUPS PENDING APPROVAL") why="mockups need your approval" ;;
          *"SKIP MOCKUPS") why="mockups skipped (default or JP)" ;;   # #272: not a gate; kept for display
          *"AWAITING GO") why="the plan needs your go" ;;
          *"EFFORT APPROVAL NEEDED") why="the effort estimate needs your approval" ;;
          *) why="needs your decision" ;;
        esac ;;
    esac
  fi
  # #456 (goal-lib/gate-answer-unseen): two gaps in the classifier above, fixed together since the second undoes the first
  # if applied alone. (a) a delivery-lead "Blocked on: needs_jp" BLOCKED is not a routing marker (markers_for
  # delivery-lead only knows DECISION/JP CONFIRMED, hooks/pipeline-markers.sh) so latest_marker drops it; it never
  # reaches $first/$mk above and the ticket keeps reading whatever it was before the lead got stuck, forever.
  # (b) a gate (MOCKUPS PENDING, AWAITING GO, …) or the lead's needs_jp above never looks past itself for JP's answer:
  # once JP posts a plain "approved" / "go" / revision feedback, the gate marker itself never changes (the orchestrator
  # clears it by relaunching the pipeline, which only happens once the goal reads active), so without this check a
  # goal can sit held, re-evaluate every sync, and never unhold even after JP answers (#390, 2026-10-23). One extra
  # comments read, author-checked (an agent-tag comment, "**[...] ...**", never counts, so this cannot loop on the
  # pipeline's own supervisor/claim notes — #427 AC4).  #620: an issue-author `**[jp] ` relay (MOCKUPS APPROVED / GO) counts, like jp_go.
  # A staging merge is not a gate JP answers by commenting: only the release moves it, so it skips this block.
  if [ "$cls" != delivered ] && [ "$staged" = 0 ]; then
    local gate_at lead_blocked_at jp_answer_at newest
    gate_at=""
    [ "$first" != none ] && [ -n "$first" ] && gate_at=$(printf '%s' "$all_c" \
      | jq -r --arg f "$first" '[.[] | select((.body | split("\n")[0] | rtrimstr("\r")) == $f)] | last | .created_at // empty')
    lead_blocked_at=$(printf '%s' "$all_c" \
      | jq -r '[.[] | select((.body | split("\n")[0] | rtrimstr("\r")) == "**[delivery-lead] BLOCKED**")
                     | select((.body | split("\n")[1] // "" | rtrimstr("\r")) | test("^Blocked on: needs_jp( |$)"))]
               | last | .created_at // empty')
    jp_answer_at=""
    [ -n "$author" ] && jp_answer_at=$(printf '%s' "$all_c" \
      | jq -r --arg a "$author" '[.[] | select(.user.login == $a) | select(((.body | startswith("**[")) | not) or (.body | split("\n")[0] | rtrimstr("\r") | test("^\\*\\*\\[jp\\] ")))]
               | last | .created_at // empty')
    if [ -n "$lead_blocked_at" ] && { [ -z "$gate_at" ] || [[ "$lead_blocked_at" > "$gate_at" ]]; } \
       && { [ -z "$jp_answer_at" ] || [[ "$lead_blocked_at" > "$jp_answer_at" ]]; }; then
      cls=waiting_jp; why="blocked on a decision only you can make"
    fi
    if [ "$cls" = waiting_jp ] && [ -n "$jp_answer_at" ]; then
      newest=$gate_at
      [ -n "$lead_blocked_at" ] && { [ -z "$newest" ] || [[ "$lead_blocked_at" > "$newest" ]]; } && newest=$lead_blocked_at
      if [ -z "$newest" ] || [[ "$jp_answer_at" > "$newest" ]]; then cls=active; why="you answered — the pipeline will re-check"; fi
    fi
  fi
  if [ "$cls" = active ]; then
    case " $labels " in
      *" agent-proposed "*)
        case " $labels " in
          *" agent-go "*|*" agent-in-progress "*) ;;
          *) cls=waiting_jp; why="not approved yet" ;;
        esac ;;
    esac
  fi
  # #428: an approved ticket that has not started (no routing marker) and whose "Depends on <ref> for starting work"
  # gate is not met cannot move (same parse as supervisor.sh promote_deferred): waiting, not active. #677: a gate is met when
  # the dependency is closed OR shipped to the integration branch (dep-shipped.sh: 0 shipped, 1 not, anything else a failed read).
  if [ "$cls" = active ] && [ "$first" = none ]; then
    local g gr gn gst
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      case "$g" in "#"*) gr="$repo"; gn="${g#\#}" ;; *) gr="${g%#*}"; gn="${g##*#}" ;; esac
      gst=$(gh api "repos/$(_goal_rest_slug "$gr")/issues/$gn" --jq '(.state // "") | ascii_upcase' 2>/dev/null) || return 1
      case "$gst" in
        OPEN|REOPENED)
          "$_GOAL_LIB_DIR/dep-shipped.sh" "$(_goal_rest_slug "$gr")" "$gn" >/dev/null 2>&1 </dev/null
          case $? in 0) ;; 1) cls=waiting_jp; why="waits on $g (not shipped yet)"; break ;; *) return 1 ;; esac ;;
        CLOSED) ;;
        *) return 1 ;;
      esac
    done <<< "$gates"
  fi
  printf '%s\t%s\t%s\t%s\n' "$cls" "$st" "${first:--}" "$why"
}

# goal_ticket_state <owner/repo> <issue> -> delivered | waiting_jp | active
goal_ticket_state() {
  local r
  r=$(_goal_ticket_eval "$1" "$2") || return 1
  printf '%s\n' "${r%%$'\t'*}"
}

# goal_snapshot — stdin: "<owner/repo#N>\t<issue state>\t<marker first line>\t<ticket class>" lines (#456: class included so a
# gate-answered/lead-blocked flip from _goal_ticket_eval changes the hash even when the marker itself never moves); prints
# the sha of the sorted lines
goal_snapshot() {
  sort | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1
}

# REST writes on the registry issue (same calls as deliver.sh; separate names so deliver.sh's own helpers stay untouched)
_goal_ensure_label() { gh api -X POST "repos/$GOAL_REGISTRY_REPO/labels" -f "name=$1" >/dev/null 2>&1 || true; }
_goal_label_add() { _goal_ensure_label "$2"; gh api -X POST "repos/$GOAL_REGISTRY_REPO/issues/$1/labels" -f "labels[]=$2" >/dev/null 2>&1; }
_goal_label_del() { gh api -X DELETE "repos/$GOAL_REGISTRY_REPO/issues/$1/labels/$2" >/dev/null 2>&1 || true; }
_goal_note() { gh api -X POST "repos/$GOAL_REGISTRY_REPO/issues/$1/comments" -f "body=$2" >/dev/null 2>&1; }
_goal_close() { gh api -X PATCH "repos/$GOAL_REGISTRY_REPO/issues/$1" -f "state=closed" >/dev/null 2>&1; }

# Goal step (#195) — keep the delivery lead of every goal pinned to this host alive until its scope is delivered:
#     registry sync (throttled), cache mirror, completion / waiting-on-JP / no-progress parking, relaunch pacing.
#     goal_step is called from supervisor.sh step 3d. Goal pids are coordinators: not counted in count_running, gated by power_ok, MEM_FLOOR_MB and MAX_GOALS only, and a
#     goal launch never sets the orchestrator `launched` flag. Registry state lives on GitHub; $PIPE/goal-<id>.* is a cache.
GOAL_ERR_PUSHED=0
GOAL_CAN_LAUNCH=1
GOAL_SYNC_DUE=0
GOAL_RELEASE=""

goal_release() {  # commit SHA of the checkout (release tag for captured errors)
  [ -n "$GOAL_RELEASE" ] || GOAL_RELEASE=$(git -C "$HERE" rev-parse HEAD 2>/dev/null | cut -c1-7)
  printf '%s' "${GOAL_RELEASE:-unknown}"
}
goal_err() {  # slog with the [goal] route, release + host; one status push per tick. Never put tokens or brief text in $*.
  slog "[goal] error: $* (release=$(goal_release) host=$HOST)"
  pipeline_event error --arg level error --arg route supervisor/goal --arg release "$(goal_release)" --arg message "$*"
  if [ "$GOAL_ERR_PUSHED" -eq 0 ]; then GOAL_ERR_PUSHED=1; report_status_async "goal-error"; fi
}

# ---- cross-repo label goals (#319) ----------------------------------------------------------------------------
# Label lifecycle and go-granting. REST only. Shared by deliver.sh (register) and goal_sync / goal_deliver.

_goal_issue_label_add() { gh api -X POST "repos/$1/issues/$2/labels" -f "labels[]=$3" >/dev/null 2>&1; }
_goal_issue_label_del() { gh api -X DELETE "repos/$1/issues/$2/labels/$(_goal_uri "$3")" >/dev/null 2>&1 || true; }

# goal_body_v2 <block json> <granted date> -> the registry issue body: first line, the one fenced json block (the machine
# source, `granted` list included) and, once go was granted, the human-readable "Go-granted:" record.
goal_body_v2() {
  printf 'Goal: %s\n\n```json\n%s\n```\n' "$(printf '%s' "$1" | jq -r .title)" "$1"
  if [ "$(printf '%s' "$1" | jq -r '(.go // false)')" = true ]; then
    printf '\nGo-granted: %s\n' "$2"
    printf '%s' "$1" | jq -r '(.granted // [])[] | "- " + .'
  fi
}

_goal_patch_body() {  # <registry issue> <body> -> the updated issue JSON
  jq -nc --arg b "$2" '{body:$b}' | gh api -X PATCH "repos/$GOAL_REGISTRY_REPO/issues/$1" --input -
}

# goal_requirements_ok <owner/repo#N> -> 0 when the requirements ticket exists (open or closed) and its body is non-empty
goal_requirements_ok() {
  local ref="${1:-}" repo n body
  case "$ref" in */*#[0-9]*) ;; *) return 1 ;; esac
  repo="${ref%%#*}"; n="${ref##*#}"
  body=$(gh api "repos/$repo/issues/$n" --jq '.body // ""' 2>/dev/null) || return 1
  [ -n "$(printf '%s' "$body" | tr -d '[:space:]')" ]
}

# _goal_grant_rows <include_sentry 0|1> <granted json array> — reads "owner/repo<TAB>n<TAB>state<TAB>labels-csv" lines on stdin
# and prints the new granted array. Open tickets get agent-go (agent-proposed removed) unless Business-Intelligence, source:sentry
# (without include_sentry) or already in the granted list: the grant is applied once per ticket, so an agent-go JP removed later
# is never re-added. Every refusal or failed write logs `repo=<owner/repo> issue=<n> reason=<text>` (no ticket text).
# Exit 1 when a label write failed; that ticket is not recorded (retried next sync).
_goal_grant_rows() {
  local sentry=$1 granted=$2 r n labels st ref rc=0
  while IFS=$'\t' read -r r n st labels; do
    [ -n "$n" ] || continue
    [ "$st" = open ] || continue
    ref="$r#$n"
    if printf '%s' "$granted" | jq -e --arg x "$ref" 'index($x) != null' >/dev/null; then continue; fi
    if _goal_is_bi "$r"; then slog "repo=$r issue=$n reason=Business-Intelligence is never part of a goal, no agent-go"; continue; fi
    if direct_route_repo "$r"; then slog "repo=$r issue=$n reason=direct-route repo, never agent-go (#632)"; continue; fi
    case ",$labels," in *",source:sentry,"*) [ "$sentry" = 1 ] || { slog "repo=$r issue=$n reason=source:sentry ticket skipped (goal has no --include-sentry)"; continue; } ;; esac
    case ",$labels," in
      *",agent-go,"*) ;;
      *)
        _goal_issue_label_add "$r" "$n" agent-go || { slog "repo=$r issue=$n reason=agent-go label write failed, retried at the next sync"; rc=1; continue; }
        case ",$labels," in *",agent-proposed,"*) _goal_issue_label_del "$r" "$n" agent-proposed ;; esac ;;
    esac
    granted=$(printf '%s' "$granted" | jq -c --arg x "$ref" '. + [$x]')
  done
  printf '%s\n' "$granted"
  return $rc
}

# _goal_grant_go <label> <include_sentry 0|1> <granted json array> <repo>… -> prints the new granted array (label goals).
# Exit 1 when a read failed or a label write failed.
_goal_grant_go() {
  local label=$1 sentry=$2 granted=$3 r js rows="" rc=0
  shift 3
  for r in "$@"; do
    _goal_is_bi "$r" && continue
    if direct_route_repo "$r"; then slog "repo=$r reason=direct-route repo, its labelled tickets are never granted agent-go (#632)"; continue; fi
    js=$(_goal_label_issues "$r" "$label" open) || return 1
    rows+=$(printf '%s' "$js" | jq -r --arg r "$r" '.[] | "\($r)\t\(.number)\topen\t\([.labels[].name] | join(","))"')$'\n'
  done
  _goal_grant_rows "$sentry" "$granted" <<< "$rows" || rc=1
  return $rc
}

# _goal_grant_scope <spec> <id> <include_sentry 0|1> <granted json array> -> prints the new granted array (milestone / #N / msall
# goals, #410): the open tickets of the goal's scope (_goal_scope_rows) go through the same _goal_grant_rows.
# Exit 1 when the scope or a ticket could not be read, or a label write failed.
_goal_grant_scope() {
  local spec=$1 id=$2 sentry=$3 granted=$4 srows lines="" ref st labels r n rc=0
  srows=$(GOAL_SCOPE_LABELS=1 _goal_scope_rows "$spec" "$id") || return 1   # rows carry the label CSV: no per-ticket GET
  while IFS=$'\t' read -r ref st labels; do
    [ "$st" = open ] || continue
    r="${ref%%#*}"; n="${ref##*#}"
    if printf '%s' "$granted" | jq -e --arg x "$ref" 'index($x) != null' >/dev/null; then continue; fi
    lines+="$r"$'\t'"$n"$'\topen\t'"$labels"$'\n'   # BI / sentry refusals are logged by _goal_grant_rows
  done <<< "$srows"
  _goal_grant_rows "$sentry" "$granted" <<< "$lines" || rc=1
  return $rc
}

# _goal_proj_repos <spec> <id> -> the JSON array (jq unique order) of the repos of a project goal's items (direct-route repos left out, as at register);
# exit 1, nothing printed, when the scope is unreadable or has no dispatchable repo.
_goal_proj_repos() {
  local rows r out=""
  rows=$(_goal_scope_rows "$1" "$2" 2>/dev/null) || return 1
  for r in $(printf '%s\n' "$rows" | cut -f1 | sed -E 's/#[0-9]+$//' | sort -u); do
    direct_route_repo "$r" || out="$out$r"$'\n'
  done
  [ -n "$out" ] || return 1
  printf '%s' "$out" | jq -Rsc 'split("\n") | map(select(. != "")) | unique'
}

# _goal_sync_grant <goal json> — an approved goal (go:true in its block: label, milestone or #N) gives agent-go to in-scope tickets that arrived since
# (any repo of the goal); the registry block and body record each grant.
_goal_sync_grant() {
  local g=$1 block id issue label sentry granted new repos body date nrepos
  block=$(printf '%s' "$g" | jq -c '.block // empty'); [ -n "$block" ] || return 0
  [ "$(printf '%s' "$block" | jq -r '(.go // false) == true')" = true ] || return 0
  id=$(printf '%s' "$g" | jq -r .id); issue=$(printf '%s' "$g" | jq -r .issue)
  sentry=0; [ "$(printf '%s' "$block" | jq -r '(.include_sentry // false)')" = true ] && sentry=1
  granted=$(printf '%s' "$block" | jq -c '.granted // []')
  if [ "$(printf '%s' "$block" | jq -r '((.v // 1) == 2) and ((.label // "") != "")')" = true ]; then
    label=$(printf '%s' "$block" | jq -r .label)
    repos=$(printf '%s' "$block" | jq -r '(.repos // [])[]')
    # shellcheck disable=SC2086
    new=$(_goal_grant_go "$label" "$sentry" "$granted" $repos) || { goal_err "cannot grant go on every labelled ticket of $id"; }
  else   # milestone / #N / msall goal (#410): go lives in the block, the scope is read live
    new=$(_goal_grant_scope "$(printf '%s' "$block" | jq -r '.spec // empty')" "$id" "$sentry" "$granted") || { goal_err "cannot grant go on every in-scope ticket of $id"; }
  fi
  [ -n "$new" ] || return 0
  nrepos=""
  if [ "$(goal_parse "$(printf '%s' "$block" | jq -r '.spec // empty')" 2>/dev/null | cut -f2)" = proj ]; then
    # #736: the repos recorded in the block follow the project's items (a repo that joined through a new item), so a host that cannot read
    # the project still knows which repos the goal touches (feedback coverage, overlap guard)
    nrepos=$(_goal_proj_repos "$(printf '%s' "$block" | jq -r .spec)" "$id") || nrepos=""
    [ "$nrepos" = "$(printf '%s' "$block" | jq -c '(.repos // []) | unique')" ] && nrepos=""
  fi
  [ "$new" != "$granted" ] || [ -n "$nrepos" ] || return 0
  block=$(printf '%s' "$block" | jq -c --argjson n "$new" '.granted = $n')
  [ -z "$nrepos" ] || block=$(printf '%s' "$block" | jq -c --argjson r "$nrepos" '.repos = $r')
  date=$(printf '%s' "$block" | jq -r '(.granted_at // empty)'); [ -n "$date" ] || date=$(date -u +%F)
  body=$(goal_body_v2 "$block" "$date")
  _goal_patch_body "$issue" "$body" >/dev/null 2>&1 || goal_err "cannot record the go grants of $id on the registry issue"
}

# _goal_label_cleanup <label> <repo>… — close-time lifecycle: strip the label from every remaining OPEN ticket, then rename
# the label to "<label> (done)" (or delete it when a "(done)" label already exists). Idempotent: reads only once done.
# Returns 1 (after goal_err) when any step failed; the caller keeps a retry marker.
_goal_label_cleanup() {
  local label=$1 r js n out rc=0 done_label
  shift
  done_label="$label (done)"
  for r in "$@"; do
    _goal_is_bi "$r" && continue
    if js=$(_goal_label_issues "$r" "$label" open); then
      for n in $(printf '%s' "$js" | jq -r '.[].number'); do
        out=$(gh api -X DELETE "repos/$r/issues/$n/labels/$(_goal_uri "$label")" 2>&1) \
          || case "$out" in *"404"*|*"Not Found"*) ;; *) goal_err "cannot strip the goal label from $r#$n"; rc=1 ;; esac
      done
    else goal_err "cannot list the open tickets of the goal label in $r"; rc=1; continue; fi
    out=$(gh api "repos/$r/labels/$(_goal_uri "$label")" 2>&1) || {
      case "$out" in *"404"*|*"Not Found"*) continue ;; *) goal_err "cannot read the goal label in $r"; rc=1; continue ;; esac
    }
    if gh api "repos/$r/labels/$(_goal_uri "$done_label")" >/dev/null 2>&1; then
      gh api -X DELETE "repos/$r/labels/$(_goal_uri "$label")" >/dev/null 2>&1 || { goal_err "cannot delete the stripped goal label in $r"; rc=1; }
    else
      gh api -X PATCH "repos/$r/labels/$(_goal_uri "$label")" -f "new_name=$done_label" >/dev/null 2>&1 \
        || { goal_err "cannot rename the goal label in $r"; rc=1; }
    fi
  done
  return $rc
}

# goal_label_close <id> <label> <repos csv> — run the close-time lifecycle; a failure leaves $PIPE/goalclean-<id>.json so
# goal_sync retries it (the goal's own files are removed at close).
goal_label_close() {
  local repos
  repos=$(printf '%s' "$3" | tr ',' ' ')
  # shellcheck disable=SC2086
  if _goal_label_cleanup "$2" $repos; then rm -f "$PIPE/goalclean-$1.json"
  else jq -nc --arg l "$2" --arg r "$3" '{label:$l, repos:$r}' > "$PIPE/goalclean-$1.json" 2>/dev/null || goal_err "cannot write the cleanup marker of $1"; fi
}

# _goal_cleanup_retry <registry json> — retry markers left by a failed close; dropped when an active goal reuses the label
_goal_cleanup_retry() {
  local f id label repos
  for f in "$PIPE"/goalclean-*.json; do
    [ -e "$f" ] || break
    id=$(basename "$f" .json); id=${id#goalclean-}
    label=$(jq -r '.label // empty' "$f" 2>/dev/null); repos=$(jq -r '.repos // empty' "$f" 2>/dev/null)
    if [ -z "$label" ] || [ -z "$repos" ]; then rm -f "$f"; continue; fi
    if printf '%s' "$1" | jq -e --arg l "$label" 'any(.[]; (.block.label // "") == $l and (.st == "queued" or .st == "active" or .st == "held" or .st == "waiting_jp"))' >/dev/null; then
      rm -f "$f"; continue
    fi
    goal_label_close "$id" "$label" "$repos"
  done
}

goal_mirror() {  # <id> <state> [<scope_total> <scope_delivered>] — the cache fields the status page (#197) reads
  local f="$PIPE/goal-$1.json" ts
  [ -f "$f" ] || return 0
  ts=$(date -u +%FT%TZ)
  if [ -n "${3:-}" ]; then
    jq -c --arg s "$2" --arg t "$ts" --argjson n "$3" --argjson d "$4" \
      '. + {state:$s, last_cycle_at:$t, scope_total:$n, scope_delivered:$d}' "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
  else
    jq -c --arg s "$2" --arg t "$ts" '. + {state:$s, last_cycle_at:$t}' "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
  fi
  rm -f "$f.tmp"
  return 0
}

goal_sync() {  # registry -> local: rebuild missing caches, propagate stop/close; goals pinned to another host are ignored
  local reg g id n st host block f cur
  reg=$(_goal_registry_json 2>"${TMPDIR:-/tmp}/goal-r.$$") || { goal_err "cannot read the goal registry: $(head -1 "${TMPDIR:-/tmp}/goal-r.$$" 2>/dev/null)"; rm -f "${TMPDIR:-/tmp}/goal-r.$$"; return 0; }
  rm -f "${TMPDIR:-/tmp}/goal-r.$$"
  goal_queue_save "$reg"
  goal_queue_derive "$reg"
  goal_names_fill "$reg"
  if goal_serial; then
    for cur in $(printf '%s' "$reg" | jq -r '.[] | select(.st == "unreadable") | .issue' 2>/dev/null); do
      goal_err "registry issue #$cur has no readable goal block: it is skipped (it blocks no other goal); fix or close it"
    done
    goal_slot_scope_save "$reg"
    cur=$(jq -r '.slot // "free"' "$PIPE/$GOAL_QUEUE_FILE_NAME" 2>/dev/null) || cur=""
    if [ -n "$cur" ] && [ "$cur" != "$(cat "$PIPE/goal-slot.last" 2>/dev/null)" ]; then
      slog "[goal] goal slot (GOAL_SERIAL=1): $cur"; echo "$cur" > "$PIPE/goal-slot.last"
    fi
  else rm -f "$PIPE/goal-slot-scope" "$PIPE/goal-slot.last"; fi
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    host=$(printf '%s' "$g" | jq -r '(.host // "") | ascii_downcase')
    id=$(printf '%s' "$g" | jq -r '.id // empty'); n=$(printf '%s' "$g" | jq -r '.issue // empty'); st=$(printf '%s' "$g" | jq -r '.st')
    block=$(printf '%s' "$g" | jq -c '.block // {}')
    if [ -n "$id" ] && [ -n "$host" ] && [ "$host" != "$GOAL_THIS_HOST" ] \
       && [ "$(jq -r '(.host // "") | ascii_downcase' "$PIPE/goal-$id.json" 2>/dev/null)" = "$GOAL_THIS_HOST" ] \
       && [ "$(jq -r '.issue // empty' "$PIPE/goal-$id.json" 2>/dev/null)" = "$n" ]; then
      goal_kill "$id"   # re-pinned to another host: drop the lead and the cache so only the new owner runs it
      rm -f "$PIPE"/goal-"$id".*
      slog "[goal] $id re-pinned to $host — local lead and cache dropped"
      continue
    fi
    if goal_serial && [ "$st" = queued ] && [ -n "$id" ] \
       && [ "$(jq -r '(.host // "") | ascii_downcase' "$PIPE/goal-$id.json" 2>/dev/null)" = "$GOAL_THIS_HOST" ] \
       && [ "$(jq -r '.issue // empty' "$PIPE/goal-$id.json" 2>/dev/null)" = "$n" ] \
       && ! kill -0 "$(cat "$PIPE/goal-$id.pid" 2>/dev/null)" 2>/dev/null; then
      # GOAL_SERIAL=1: back in the queue with no lead running here (a requeue whose local cleanup failed, or a hand edit).
      # A live lead is never killed for this: a queued label that a start failed to remove must not end a running cycle.
      _goal_drop_local "$id"
      slog "[goal] $id is queued in the registry — local cache dropped"
      continue
    fi
    [ "$host" = "$GOAL_THIS_HOST" ] || continue
    [ -n "$id" ] && [ -n "$n" ] || continue
    case "$st" in
      stopped|delivered)
        ls "$PIPE"/goal-"$id".* >/dev/null 2>&1 || continue
        # act only on the issue the cache tracks: an old closed issue sharing the id must not kill a re-registered goal
        [ "$(jq -r '.issue // empty' "$PIPE/goal-$id.json" 2>/dev/null)" = "$n" ] || continue
        goal_kill "$id"
        # a label goal (#319): strip the label from the open tickets and mark it done, before its cache is dropped
        if [ "$(printf '%s' "$block" | jq -r '((.v // 1) == 2) and ((.label // "") != "")')" = true ]; then
          goal_label_close "$id" "$(printf '%s' "$block" | jq -r .label)" "$(printf '%s' "$block" | jq -r '(.repos // []) | join(",")')"
        fi
        # drop the local files (as the re-pin branch does) so the next sync does not match this goal again; resume rebuilds the cache
        rm -f "$PIPE"/goal-"$id".* || goal_err "cannot remove the local files of $id"
        slog "[goal] $id closed in the registry ($st) — stopped" ;;
      unreadable) ;;
      *)
        f="$PIPE/goal-$id.json"
        cur=$(jq -r '.issue // empty' "$f" 2>/dev/null)
        if [ "$cur" != "$n" ]; then
          block=$(printf '%s' "$g" | jq -c '.block')
          printf '%s' "$block" | jq -c --argjson n "$n" '. + {issue: $n}' > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" \
            || goal_err "cannot write the cache of $id"
          rm -f "$f.tmp"
        fi
        # the project and the priority recorded in the registry block (goal-project.sh, `deliver.sh priority` on either host)
        # reach the cache the status page reads: a priority set on the other host used to stay stale here for good
        if [ -f "$f" ] && [ "$(jq -c '[.project // null, .priority // null]' "$f" 2>/dev/null)" != "$(printf '%s' "$block" | jq -c '[.project // null, .priority // null]')" ]; then
          jq -c --argjson b "$(printf '%s' "$block" | jq -c '{project: (.project // null), priority: (.priority // null)}')" '. + $b' "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
          rm -f "$f.tmp"
        fi
        # .held holds "registry" once the registry confirmed the park (goal_park after its label write, or this sync)
        if [ "$st" = held ]; then echo registry > "$PIPE/goal-$id.held"; else
          if [ "$(cat "$PIPE/goal-$id.held" 2>/dev/null)" = registry ]; then
            # #514: confirmed held, no longer held in the registry = resumed, possibly by `deliver.sh resume` on the other
            # host, which only edits the registry. Clear here what a local resume clears, or the stale streaks and the last
            # attempt's fast .exit re-park the goal at its first decision. A park whose label write failed was never
            # confirmed: it is lifted as before, streaks kept.
            _goal_reset_streaks "$id" resume
            slog "[goal] $id resumed in the registry — launch-failure and no-progress streaks cleared"
          fi
          rm -f "$PIPE/goal-$id.held"
          # lift .stopped only when the registry itself confirmed that stop (resumed elsewhere); an unconfirmed local stop
          # whose registry write failed stays in force
          [ "$(cat "$PIPE/goal-$id.stopped" 2>/dev/null)" = registry ] && rm -f "$PIPE/goal-$id.stopped"
        fi
        if [ "$st" = waiting_jp ] && [ ! -f "$PIPE/goal-$id.waiting" ]; then echo "(from registry)" > "$PIPE/goal-$id.waiting"; fi
        _goal_sync_grant "$g" ;;
    esac
  done <<< "$(printf '%s' "$reg" | jq -c '.[]')"
  _goal_cleanup_retry "$reg"
  goal_project_tick "$reg" || true   # per-goal GitHub Project mirror, background and throttled; never blocks or fails the sync
}

# _goal_granted_rows <id> [granted json array] -> full-shape scope rows of the go-granted tickets (empty when none)
_goal_granted_rows() {
  local g=${2:-} refs ref repo n info
  [ -n "$g" ] || g=$(jq -c '.granted // []' "$PIPE/goal-$1.json" 2>/dev/null)
  refs=$(printf '%s' "${g:-[]}" | jq -r '.[]?' 2>/dev/null)
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    repo=${ref%%#*}; n=${ref##*#}
    if ! info=$(gh api "repos/$(_goal_rest_slug "$repo")/issues/$n" 2>/dev/null) || [ -z "$info" ]; then
      goal_err "goal $1: cannot read granted ticket $ref"; return 1
    fi
    printf '%s' "$info" | jq -r --arg r "$repo" --argjson l 0 --argjson full 1 "$_GOAL_ROW_JQ"'row' || return 1
  done <<< "$refs"
}

# goal_eval <id> <spec> — live scope + ticket classes into GE_* (current shell); exit 1 on any failed read
goal_eval() {
  local rows ref st repo n r cls istate marker why lbl au gates sr ms
  GE_TOTAL=0; GE_DELIVERED=0; GE_ACTIVE=0; GE_WAITING=0; GE_SNAP=""; GE_REFS=""; GE_DIRECT=""; GE_NOTLIVE=0; GE_NOTLIVE_WHY=""
  # $3: explicit "ref<TAB>state" rows. Live rows carry labels, author, start-gate refs and state_reason too (#548/#557: no
  # per-ticket issue read).
  if [ -n "${3:-}" ]; then rows=$3; else
    rows=$(GOAL_SCOPE_FULL=1 _goal_scope_rows "$2" "$1") || return 1
    # #605: a scope that reads empty (release automation moved the shipped tickets out of the milestone, or the label is
    # gone) falls back to the go-granted list, read as real tickets so a shipped one counts as delivered. $4 = granted
    # JSON array (registry block); default the local goal cache. A failed read fails closed, never "empty".
    if [ -z "$rows" ]; then rows=$(_goal_granted_rows "$1" "${4:-}") || return 1; fi
  fi
  while IFS=$'\t' read -r ref st lbl au gates sr ms; do
    [ -n "$ref" ] || continue
    # #632: a direct-route ticket is the interactive session's, not the goal's: no total, no class, no read; GE_DIRECT names
    # it (ref per line) so the lead's brief and report can list it. It can never keep a goal active or block its delivery.
    if direct_route_repo "${ref%%#*}"; then GE_DIRECT="$GE_DIRECT$ref"$'\n'; continue; fi
    if [ "$st" = closed ]; then
      # #557: a closed issue only counts as delivered when GitHub says it was actually completed. "not_planned" (closed
      # as a duplicate, wontfix, or by mistake while still in the goal's scope) never shipped anything, so it must not
      # let the goal close silently — surface it to JP instead. An unknown/missing state_reason (explicit fallback rows
      # with no 6th column, or an older API shape) keeps the old fail-open behavior: delivered.
      r=$(_goal_closed_eval "${ref%%#*}" "${ref##*#}" "$sr")
      IFS=$'\t' read -r cls istate marker why <<< "$r"
    else
      repo=${ref%%#*}; n=${ref##*#}
      r=$(_goal_ticket_eval "$repo" "$n" "$st" "$lbl" "$au" "$gates" "$sr" "$ms") || return 1
      IFS=$'\t' read -r cls istate marker why <<< "$r"
    fi
    GE_TOTAL=$((GE_TOTAL + 1))
    case "$cls" in
      delivered) GE_DELIVERED=$((GE_DELIVERED + 1)) ;;
      waiting_jp) GE_WAITING=$((GE_WAITING + 1)) ;;
      *) GE_ACTIVE=$((GE_ACTIVE + 1)) ;;
    esac
    GE_SNAP="$GE_SNAP$ref	$istate	$marker	$cls
"
    GE_REFS="$GE_REFS$ref	$cls	$why
"
  done <<< "$rows"
  # Done means on prod (JP, 2026-11-16): a goal whose tickets are all delivered is complete only when verify-shipped.sh exits 0
  # for every merged PR of those tickets. Until then it reads as active (never delivered), so the goal is not closed and
  # the lead keeps getting relaunched; goal_park names the reason, and the snapshot carries the verdict so a PR landing counts as progress.
  if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_DELIVERED" -eq "$GE_TOTAL" ]; then
    if _goal_ship_gate "$1"; then rm -f "$PIPE/goal-$1.notlive"
    else
      GE_NOTLIVE=1
      mkdir -p "$PIPE" 2>/dev/null; printf '%s\n' "$GE_NOTLIVE_WHY" > "$PIPE/goal-$1.notlive" 2>/dev/null
      GE_DELIVERED=$((GE_TOTAL - 1)); GE_ACTIVE=$((GE_ACTIVE + 1))
      GE_SNAP="${GE_SNAP}ship-gate	NOT LIVE	$(printf '%s' "$GE_NOTLIVE_WHY" | tr '\n\t' '  ')	active
"
      ! type slog >/dev/null 2>&1 || slog "[goal] $1: all $GE_TOTAL ticket(s) delivered but not live on prod — $(printf '%s' "$GE_NOTLIVE_WHY" | head -n 1)"
    fi
  fi
  return 0
}

# _goal_ship_gate <id> — 0: every merged PR of the delivered tickets is live on prod (verify-shipped.sh exit 0), or the gate is
# off (GOAL_SHIP_GATE=0) or there is no PR to check; 1: not live (or cannot be verified: fail closed). Sets GE_NOTLIVE_WHY.
# PRs are the merged PRs whose body closes a ticket (REST timeline: cross-referenced events), found once per ticket and kept in
# $PIPE/goal-<id>.shipprs ("ref<TAB>pr" or "ref<TAB>-"). GOAL_SHIP_NODEPLOY_REPOS (space separated) lists repos without a prod deploy
# workflow (verify-shipped.sh --no-deploy; default jpmoya/claude-agents, and verify-shipped.sh also detects a repo with no deploy
# workflow by itself). A failing verdict is reused for GOAL_SHIP_CACHE_SECS (default 300) while the PR set is unchanged: no GitHub
# calls on every sync for a goal that is waiting for the release bot; a passing verdict is never cached (the goal closes at once).
# GOAL_VERIFY_SHIPPED overrides the script (tests).
_goal_ship_gate() {
  local id=$1 f="$PIPE/goal-$1.shipprs" vs="${GOAL_VERIFY_SHIPPED:-$_GOAL_LIB_DIR/verify-shipped.sh}" ref cls why repo n js prs p want="" pairs="" r nd out rc agg="" bad=0
  GE_NOTLIVE_WHY=""
  [ "${GOAL_SHIP_GATE:-1}" != 0 ] || return 0
  [ -f "$vs" ] || { GE_NOTLIVE_WHY="cannot verify: $vs is missing"; return 1; }
  mkdir -p "$PIPE" 2>/dev/null; touch "$f" 2>/dev/null
  while IFS=$'\t' read -r ref cls why; do
    [ "$cls" = delivered ] || continue
    _goal_is_bi "${ref%%#*}" && continue
    want="$want$ref"$'\n'
    grep -qF -- "$ref"$'\t' "$f" 2>/dev/null && continue
    repo=${ref%%#*}; n=${ref##*#}
    js=$(_goal_get_all "repos/$(_goal_rest_slug "$repo")/issues/$n/timeline?per_page=100" 2>/dev/null) \
      || { GE_NOTLIVE_WHY="cannot verify: the timeline of $ref is unreadable"; return 1; }
    prs=$(printf '%s' "$js" | jq -r --arg r "$(printf '%s' "$(_goal_rest_slug "$repo")" | tr '[:upper:]' '[:lower:]')" --arg n "$n" '
      [.[] | select(.event == "cross-referenced") | .source.issue? | select(. != null)
         | select(.pull_request.merged_at? != null)
         | select(((.repository_url // "") | ascii_downcase | endswith("/repos/" + $r)))
         | select((.body // "") | test("(close[sd]?|fix(e[sd]|es)?|resolve[sd]?)[: ]+([A-Za-z0-9._/-]*)#" + $n + "([^0-9]|$)"; "i"))
         | .number] | unique | .[] | tostring' 2>/dev/null) \
      || { GE_NOTLIVE_WHY="cannot verify: the timeline of $ref does not parse"; return 1; }
    if [ -z "$prs" ]; then printf '%s\t-\n' "$ref" >> "$f"
    else for p in $prs; do printf '%s\t%s\n' "$ref" "$p" >> "$f"; done; fi
  done <<< "$GE_REFS"
  while IFS=$'\t' read -r ref p; do
    [ -n "$ref" ] && [ "$p" != "-" ] || continue
    printf '%s' "$want" | grep -qxF -- "$ref" || continue
    pairs="$pairs$(_goal_rest_slug "${ref%%#*}") $p"$'\n'
  done < "$f"
  [ -n "$pairs" ] || return 0   # no merged PR closes any delivered ticket (closed by hand, not planned): nothing to verify
  local vc="$PIPE/goal-$id.shipverdict" key now cached_at cached_key
  key=$(printf '%s' "$pairs" | cksum | cut -d' ' -f1); now=$(date +%s)
  if [ -f "$vc" ]; then
    read -r cached_at cached_key < "$vc" 2>/dev/null
    if [ "$cached_key" = "$key" ] && [ -n "$cached_at" ] && [ $((now - cached_at)) -lt "${GOAL_SHIP_CACHE_SECS:-300}" ] 2>/dev/null; then
      GE_NOTLIVE_WHY=$(tail -n +2 "$vc"); return 1
    fi
  fi
  for r in $(printf '%s' "$pairs" | awk '{print $1}' | sort -u); do
    prs=$(printf '%s' "$pairs" | awk -v r="$r" '$1 == r {print $2}' | sort -un | tr '\n' ' ')
    nd=""; case " ${GOAL_SHIP_NODEPLOY_REPOS:-jpmoya/claude-agents} " in *" $r "*) nd="--no-deploy" ;; esac
    # shellcheck disable=SC2086
    out=$(bash "$vs" "$r" $nd $prs 2>&1 </dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then bad=1; agg="$agg$(printf '%s' "$out" | grep -v ': SHIPPED$' | head -n 4)"$'\n'; fi
  done
  [ "$bad" -eq 0 ] && { rm -f "$vc"; return 0; }
  GE_NOTLIVE_WHY=$(printf '%s' "$agg" | sed '/^$/d' | head -n 6)
  [ -n "$GE_NOTLIVE_WHY" ] || GE_NOTLIVE_WHY="verify-shipped.sh failed"
  { printf '%s %s\n' "$now" "$key"; printf '%s\n' "$GE_NOTLIVE_WHY"; } > "$vc" 2>/dev/null
  return 1
}

goal_card() {  # <title> <status> <what's up> <needed> — the standard status card (skills/orchestrate/SKILL.md "Status card"), composed here, never parsed
  printf '%s\nSTATUS:    %s\nWHAT'"'"'S UP: %s\nNEEDED FROM YOU: %s\nTECHNICAL PROBLEM: No\nSELF-HEAL TICKETS: None\n\n' "$1" "$2" "$3" "$4"
}

goal_cards() {  # <delivered|waiting_jp> — one card block per ticket of that class (max 10)
  local want=$1 ref cls why repo n title k=0 total=0
  while IFS=$'\t' read -r ref cls why; do
    [ "$cls" = "$want" ] || continue
    total=$((total + 1))
    [ "$k" -lt 10 ] || continue
    k=$((k + 1))
    repo=${ref%%#*}; n=${ref##*#}
    title=$(gh api "repos/$repo/issues/$n" --jq .title 2>/dev/null | head -1)
    [ -n "$title" ] || title="ticket"
    if [ "$want" = delivered ]; then
      goal_card "$title ($repo #$n)" "DONE" "$([ "$why" = - ] && echo Delivered. || echo "${why}.")" "Nothing"
    elif [[ "$why" == *"(nothing needed from you)" ]]; then   # non-blocking park: nothing here is JP's to act on
      goal_card "$title ($repo #$n)" "DEPLOYED" "$why." "Nothing"
    else
      goal_card "$title ($repo #$n)" "WAITING ON YOU" "Paused until you act." "- $why"
    fi
  done <<< "$GE_REFS"
  [ "$total" -le 10 ] || printf '(and %s more)\n' "$((total - 10))"
}

goal_deliver() {  # <id> <issue> <spec>
  local id=$1 issue=$2 spec=$3 body lb
  if [ ! -f "$PIPE/goal-$id.carded" ]; then
    body="**[deliver] NOTE** card

Goal $spec: everything in scope is delivered ($GE_DELIVERED of $GE_TOTAL tickets).

$(goal_cards delivered)"
    _goal_note "$issue" "$body" || { goal_err "cannot post the delivery card of $id"; return 0; }
    touch "$PIPE/goal-$id.carded"
  fi
  _goal_label_del "$issue" goal-held
  _goal_close "$issue" || { goal_err "cannot close the registry issue of $id"; return 0; }
  lb=$(jq -r '.label // empty' "$PIPE/goal-$id.json" 2>/dev/null)
  [ -z "$lb" ] || goal_label_close "$id" "$lb" "$(jq -r '(.repos // []) | join(",")' "$PIPE/goal-$id.json")"
  rm -f "$PIPE/goal-$id".*
  slog "[goal] $id delivered — registry issue #$issue closed ($GE_DELIVERED/$GE_TOTAL)"
  report_status_async "goal"
}

goal_waiting() {  # <id> <issue> <spec>
  local id=$1 issue=$2 spec=$3 set prev body head="Goal $spec is waiting on you; nothing is running until you act."
  set=$(printf '%s' "$GE_REFS" | awk -F'\t' '$2 == "waiting_jp" {print $1 " " $3}' | sort)
  prev=$(cat "$PIPE/goal-$id.waiting" 2>/dev/null)
  [ "$prev" = "$set" ] && return 0
  # every waiting ticket is a non-blocking park (direct-route staging merge, or shipped but not yet closed): nothing is JP's
  printf '%s' "$GE_REFS" | awk -F'\t' '$2 == "waiting_jp" && $3 !~ /\(nothing needed from you\)$/ {f=1} END {exit f}' \
    && head="Goal $spec is parked on work only automation moves forward (staging promotion or a release closing its ticket); nothing is needed from you."
  body="**[deliver] NOTE** card

$head

$(goal_cards waiting_jp)"
  _goal_label_add "$issue" goal-waiting-jp || { goal_err "cannot label the registry issue of $id"; return 0; }
  _goal_note "$issue" "$body" || { goal_err "cannot post the waiting card of $id"; return 0; }
  printf '%s' "$set" > "$PIPE/goal-$id.waiting"
  slog "[goal] $id waiting on JP ($GE_WAITING ticket(s))"
}

# _goal_reset_streaks <id> [resume] (#514) — an unheld or resumed goal starts a fresh launch-failure streak: .launchfails 0,
# no .launch-failed, and a non-zero .exit is dropped because that attempt was judged already (left behind, the next decision
# would count it again and the goal would get one try fewer). A clean .exit stays: it carries no failure and paces the cycle.
# `resume` also drops what `deliver.sh resume` drops locally (.restarts .np .snap).
_goal_reset_streaks() {
  local p="$PIPE/goal-$1"
  echo 0 > "$p.launchfails"; rm -f "$p.launch-failed"
  if [ -f "$p.exit" ] && [ "$(tr -dc '0-9' < "$p.exit")" != 0 ]; then rm -f "$p.exit"; fi
  [ "${2:-}" != resume ] || rm -f "$p.restarts" "$p.np" "$p.snap"
  return 0
}

goal_park() {  # <id> <issue> [launch|idle] — `launch` (#514): parked by GOAL_MAX_LAUNCH_FAILS; `idle` (#627): by GOAL_MAX_NO_PROGRESS idle hand-offs
  local id=$1 issue=$2 why="no progress in $GOAL_MAX_NO_PROGRESS cycles"
  [ "${3:-}" = launch ] && why="could not launch in $GOAL_MAX_LAUNCH_FAILS consecutive attempts"
  [ "${3:-}" = idle ] && why="no dispatchable work in $GOAL_MAX_NO_PROGRESS consecutive cycles (idle hand-offs, scope unchanged)"
  # a goal whose tickets are all delivered but not verified on main + green prod deploy says so (verify-shipped.sh gate in goal_eval)
  if [ -s "$PIPE/goal-$id.notlive" ]; then why="not live on prod ($(head -n 1 "$PIPE/goal-$id.notlive" | cut -c1-200)); $why"; fi
  touch "$PIPE/goal-$id.held"
  if _goal_label_add "$issue" goal-held; then echo registry > "$PIPE/goal-$id.held"   # confirmed: goal_sync reads its lifting as a resume
  else goal_err "cannot label the registry issue of $id held"; fi
  _goal_note "$issue" "**[deliver] NOTE** held: $why" || goal_err "cannot post the held note of $id"
  goal_mirror "$id" held
  if [ "${3:-}" = launch ]; then   # the launch mechanism failing is an engineering alert, not a goal that stalled
    slog "[goal] $id held — $why (release=$(goal_release) host=$HOST route=goal-queue)"
    command -v notify_engineering >/dev/null 2>&1 \
      && notify_engineering "$issue" ":warning:" "Goal $id held: $why (release $(goal_release), host $HOST)" "$GOAL_REGISTRY_REPO" || true
  else
    slog "[goal] $id held — $why"
  fi
  report_status_async "held"
}

goal_tick_one() {  # <id>
  local id=$1 cache="$PIPE/goal-$1.json" spec issue pid alive=0 now la age restarts ec clean=0 run em idx wait_secs new old np seg lk="" fast=0 lf sh
  spec=$(jq -r '.spec // empty' "$cache" 2>/dev/null); issue=$(jq -r '.issue // empty' "$cache" 2>/dev/null)
  [ -n "$spec" ] && [ -n "$issue" ] || return 0
  pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then alive=1; fi
  if [ -f "$PIPE/goal-$id.stopped" ]; then [ "$alive" -eq 0 ] || goal_kill "$id"; return 0; fi
  if [ -f "$PIPE/goal-$id.held" ]; then
    # #427: a held goal is looked at once per sync: delivered when its scope is done, unheld when the snapshot moved
    if [ "$GOAL_SYNC_DUE" -eq 1 ] && { ! type gh_tier_allows >/dev/null 2>&1 || gh_tier_allows optional; }; then   # gh-budget: below GH_QUOTA_OPTIONAL_BELOW a held goal waits for the next sync
      if goal_eval "$id" "$spec"; then
        if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_DELIVERED" -eq "$GE_TOTAL" ]; then goal_deliver "$id" "$issue" "$spec"; return 0; fi
        # #443: a held goal whose every open ticket waits on JP is "waiting on JP", not "no progress": it stops holding the queue line
        if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_ACTIVE" -eq 0 ] && [ "$GE_WAITING" -gt 0 ]; then
          rm -f "$PIPE/goal-$id.held"; echo 0 > "$PIPE/goal-$id.np"; _goal_reset_streaks "$id"
          _goal_label_del "$issue" goal-held
          slog "[goal] $id unheld — waiting on JP"
          goal_mirror "$id" waiting_jp "$GE_TOTAL" "$GE_DELIVERED"
          goal_waiting "$id" "$issue" "$spec"; return 0
        fi
        new=$(printf '%s' "$GE_SNAP" | goal_snapshot); old=$(cat "$PIPE/goal-$id.snap" 2>/dev/null)
        if [ "$GE_TOTAL" -gt 0 ] && [ -n "$old" ] && [ "$new" != "$old" ]; then
          # GOAL_SERIAL=1: a goal coming back is not a new start that skips the line: it rejoins the queue
          if goal_serial && ! goal_slot_exempt "$spec"; then goal_requeue "$id" "$issue" "unheld (scope changed)"; return 0; fi
          rm -f "$PIPE/goal-$id.held"; echo 0 > "$PIPE/goal-$id.np"; _goal_reset_streaks "$id"
          _goal_label_del "$issue" goal-held
          slog "[goal] $id unheld — scope changed"
          goal_mirror "$id" active "$GE_TOTAL" "$GE_DELIVERED"; return 0
        fi
      else goal_err "goal $id evaluation failed (see the preceding error for the ticket and step)"; fi
    fi
    goal_mirror "$id" held; return 0
  fi

  if [ "$alive" -eq 1 ]; then   # alive: leave it alone; re-evaluate (mirror only) once per sync
    if [ "$GOAL_SYNC_DUE" -eq 1 ]; then
      if goal_eval "$id" "$spec"; then
        if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_ACTIVE" -eq 0 ] && [ "$GE_WAITING" -gt 0 ]; then
          goal_mirror "$id" waiting_jp "$GE_TOTAL" "$GE_DELIVERED"
        else goal_mirror "$id" active "$GE_TOTAL" "$GE_DELIVERED"; fi
        # #527: a feedback lead launched over a ticket another goal has since taken ends now (cross-host bound: one sync)
        goal_fb_yield "$id" "$GE_SNAP"
      else goal_err "goal $id evaluation failed (see the preceding error for the ticket and step)"; fi
    fi
    return 0
  fi

  # dead: is a relaunch decision due? clean end -> GOAL_CYCLE_SECS after the launch; crash/kill -> BACKOFF[.restarts]
  now=$(date +%s)
  la=$(to_epoch "$(cat "$PIPE/goal-$id.launched-at" 2>/dev/null || cat "$PIPE/goal-$id.start" 2>/dev/null)")
  if [ "${la:-0}" -gt 0 ] 2>/dev/null; then age=$((now - la)); else la=0; age=999999999; fi
  restarts=$(cat "$PIPE/goal-$id.restarts" 2>/dev/null); case "$restarts" in ''|*[!0-9]*) restarts=0 ;; esac
  if [ -f "$PIPE/goal-$id.exit" ]; then
    ec=$(tr -dc '0-9' < "$PIPE/goal-$id.exit"); [ "$ec" = 0 ] && clean=1
  fi
  ! type agents_down_exit >/dev/null 2>&1 || agents_down_exit "$PIPE/goal-$id.log" "$PIPE/goal-$id.exit"   # #837
  if [ -f "$PIPE/goal-$id.yielded" ]; then
    # #527: ended by goal_fb_yield (another goal took a ticket over), not a crash or a launch failure: relaunch at once
    # with a fresh brief; the exit code the kill left is ignored and no backoff, restart or launch-failure is counted
    clean=1; restarts=0; wait_secs=0
  elif [ "$clean" -eq 1 ]; then
    restarts=0; wait_secs=$GOAL_CYCLE_SECS
  else
    run=$age
    if [ -f "$PIPE/goal-$id.exit" ] && [ "$la" -gt 0 ]; then
      em=$(file_mtime "$PIPE/goal-$id.exit")
      if [ -n "$em" ]; then run=$((em - la)); [ "$em" -le "$now" ] && age=$((now - em)); fi   # backoff counts from the crash
    fi
    if [ "$run" -lt "$MIN_RUN_SECS" ]; then   # transient (rate limit, OOM, API error): the longer backoff
      fast=1   # #514: the lead died before doing any work — a launch failure, not a cycle with no progress
      idx=$restarts; [ "$idx" -ge "${#TRANSIENT_BACKOFF[@]}" ] && idx=$(( ${#TRANSIENT_BACKOFF[@]} - 1 ))
      wait_secs=${TRANSIENT_BACKOFF[$idx]}
    else
      idx=$restarts; [ "$idx" -ge "${#BACKOFF[@]}" ] && idx=$(( ${#BACKOFF[@]} - 1 ))
      wait_secs=${BACKOFF[$idx]}
    fi
  fi
  if [ -f "$PIPE/goal-$id.idle" ]; then   # #627: the lead found nothing it may dispatch: hand the slot to the next queued goal
    if goal_serial && ! goal_slot_exempt "$spec"; then
      local qn qids icnt isnap
      # the scope is read first (one evaluation): a delivered goal closes and a goal whose every open ticket waits on JP is
      # "waiting on JP" (frees the slot, resumes by itself when a ticket moves) — neither rotates through the queue
      if ! goal_eval "$id" "$spec"; then goal_err "goal $id evaluation failed before the hand-off (see the preceding error); retrying next tick"; return 0; fi
      if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_DELIVERED" -eq "$GE_TOTAL" ]; then rm -f "$PIPE/goal-$id.idle"; goal_deliver "$id" "$issue" "$spec"; return 0; fi
      if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_ACTIVE" -eq 0 ] && [ "$GE_WAITING" -gt 0 ]; then
        rm -f "$PIPE/goal-$id.idle" "$PIPE/goal-$id.launchfails" "$PIPE/goal-$id.launch-failed"
        goal_mirror "$id" waiting_jp "$GE_TOTAL" "$GE_DELIVERED"
        goal_waiting "$id" "$issue" "$spec"; return 0
      fi
      # #814: all tickets delivered, only the prod ship gate fails (GE_NOTLIVE=1, counted active above): the goal's own work is
      # finished and only an evaluation closes it, and only a locally owned goal gets one (a requeued goal is never evaluated or
      # delivered again): keep the slot, so the next tick that evaluates the goal closes it once the deploy is green
      if [ "$GE_NOTLIVE" -eq 1 ]; then
        rm -f "$PIPE/goal-$id.idle"
        slog "[goal] $id idle but keeps the slot (delivered, waiting on the prod deploy)"
        return 0
      fi
      # fail closed on the read AND on the queue jq: never hand off (or keep the slot) on a guess
      qids=$(_goal_registry_json 2>/dev/null | _goal_queue_jq ' | .queued | map(.id) | .[]' 2>/dev/null; [ "${PIPESTATUS[0]}${PIPESTATUS[1]}" = 00 ]) \
        || { goal_err "goal $id: cannot read the registry to hand off the slot; retrying next tick"; return 0; }
      qn=$(printf '%s\n' "$qids" | tr -d '"' | grep -vxF -e "$id" | grep -c .)
      if [ "$qn" -ge 1 ]; then
        # consecutive hand-offs with an unchanged scope snapshot count like no-progress cycles (.np): the count and the
        # snapshot travel in the registry block (the local state is dropped by the requeue) and the GOAL_MAX_NO_PROGRESS-th
        # holds the goal exactly as a stalled one; a scope change in between starts the count over
        new=$(printf '%s' "$GE_SNAP" | goal_snapshot)
        isnap=$(jq -r '.idle_snap // ""' "$cache" 2>/dev/null); icnt=$(jq -r '.idle_handoffs // 0' "$cache" 2>/dev/null)
        case "$icnt" in ''|*[!0-9]*) icnt=0 ;; esac
        if [ "$new" = "$isnap" ]; then icnt=$((icnt + 1)); else icnt=1; fi
        if [ "$icnt" -ge "$GOAL_MAX_NO_PROGRESS" ]; then
          rm -f "$PIPE/goal-$id.idle"; echo "$new" > "$PIPE/goal-$id.snap"; echo "$icnt" > "$PIPE/goal-$id.np"   # .snap: the #427 unhold-on-change check
          goal_park "$id" "$issue" idle; return 0
        fi
        if goal_requeue "$id" "$issue" "no dispatchable work: slot handed to the queue" defer "$icnt" "$new"; then
          _goal_note "$issue" "**[deliver] NOTE** slot handed off: no dispatchable work; back in the queue behind $qn goal(s) (idle cycle $icnt/$GOAL_MAX_NO_PROGRESS)" || goal_err "goal $id: cannot post the hand-off note"
          # the sync's queue cache was written before this tick: refresh it so the next candidate shows (and starts) now
          local fresh; fresh=$(_goal_registry_json 2>/dev/null) && goal_queue_save "$fresh"
        fi
        return 0
      fi
      rm -f "$PIPE/goal-$id.idle"
      slog "[goal] $id idle but keeps the slot (no goal queued)"
    else rm -f "$PIPE/goal-$id.idle"; fi
  fi
  lf=$(cat "$PIPE/goal-$id.launchfails" 2>/dev/null); case "$lf" in ''|*[!0-9]*) lf=0 ;; esac
  if [ -f "$PIPE/goal-$id.launch-failed" ]; then
    # #514: goal_launch itself failed (nothing ran, .launched-at is the older attempt's): back off from that failure,
    # TRANSIENT_BACKOFF[streak], so a short GitHub blip is ridden out instead of parking the goal within three ticks
    idx=$lf; [ "$idx" -ge "${#TRANSIENT_BACKOFF[@]}" ] && idx=$(( ${#TRANSIENT_BACKOFF[@]} - 1 ))
    wait_secs=${TRANSIENT_BACKOFF[$idx]}
    em=$(file_mtime "$PIPE/goal-$id.launch-failed")
    if [ -n "$em" ] && [ "$em" -le "$now" ]; then age=$((now - em)); fi
  fi
  # a usage-limit exit (last launch segment only) is not a crash: wait RATE_LIMIT_BACKOFF_SECS and never count it (#417)
  seg=$(mktemp "${TMPDIR:-/tmp}/goal-exit.XXXXXX" 2>/dev/null) || seg=""
  if [ -n "$seg" ]; then
    last_launch_segment_line "$PIPE/goal-$id.log" > "$seg" 2>/dev/null
    lk=$(limit_kind_of "$seg"); rm -f "$seg"
    [ -n "$lk" ] && [ "$RATE_LIMIT_BACKOFF_SECS" -gt "$wait_secs" ] && wait_secs=$RATE_LIMIT_BACKOFF_SECS
  fi
  [ "$age" -ge "$wait_secs" ] || return 0
  # evaluating costs one gh read per ticket: a goal parked on JP is looked at once per sync, others whenever they could launch
  if [ "$GOAL_SYNC_DUE" -ne 1 ]; then
    [ "$GOAL_CAN_LAUNCH" -eq 1 ] && [ ! -f "$PIPE/goal-$id.waiting" ] || return 0
  fi
  if ! goal_eval "$id" "$spec"; then goal_err "goal $id evaluation failed (see the preceding error for the ticket and step)"; return 0; fi

  if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_DELIVERED" -eq "$GE_TOTAL" ]; then   # an empty scope never lands here
    goal_deliver "$id" "$issue" "$spec"; return 0
  fi
  if [ "$GE_TOTAL" -gt 0 ] && [ "$GE_ACTIVE" -eq 0 ] && [ "$GE_WAITING" -gt 0 ]; then
    # #514: waiting on JP is not a launch failure: the streak ends here, as on the #443 unhold path
    rm -f "$PIPE/goal-$id.launchfails" "$PIPE/goal-$id.launch-failed"
    goal_mirror "$id" waiting_jp "$GE_TOTAL" "$GE_DELIVERED"
    goal_waiting "$id" "$issue" "$spec"; return 0
  fi
  if goal_serial && ! goal_slot_exempt "$spec"; then
    # GOAL_SERIAL=1 (one goal for both hosts): a goal back from waiting on JP rejoins the queue; an active goal that does not
    # hold the slot (a hand launch, or one already running when the mode was switched on) ended its cycle: back to the queue.
    # The slot is read fresh from the registry here (one read per relaunch decision); its in-flight tickets are untouched.
    if [ -f "$PIPE/goal-$id.waiting" ]; then goal_requeue "$id" "$issue" "a ticket is active again after waiting on JP"; return 0; fi
    sh=$(goal_slot_holder fresh) || { goal_err "cannot read the goal registry to check the goal slot for $id; retrying next tick"; return 0; }
    if [ -n "$sh" ] && [ "$sh" != "$id" ]; then goal_requeue "$id" "$issue" "cycle ended while $sh holds the goal slot"; return 0; fi
  fi
  goal_mirror "$id" active "$GE_TOTAL" "$GE_DELIVERED"
  if [ -f "$PIPE/goal-$id.waiting" ]; then   # a ticket is active again: resume
    _goal_label_del "$issue" goal-waiting-jp
    rm -f "$PIPE/goal-$id.waiting"
  fi

  [ "$GOAL_CAN_LAUNCH" -eq 1 ] || return 0
  # progress: unchanged snapshot (or an empty scope) = no progress; GOAL_MAX_NO_PROGRESS of them in a row parks the goal
  new=$(printf '%s' "$GE_SNAP" | goal_snapshot)
  old=$(cat "$PIPE/goal-$id.snap" 2>/dev/null)
  np=$(cat "$PIPE/goal-$id.np" 2>/dev/null); case "$np" in ''|*[!0-9]*) np=0 ;; esac
  if [ -n "$lk" ]; then   # usage-limit exit: np and snap stay as they were (launchfails too)
    slog "[goal] $id rate-limited limit=$lk backoff=${RATE_LIMIT_BACKOFF_SECS}s"
  elif [ -f "$PIPE/goal-$id.launch-failed" ] || [ "$fast" -eq 1 ]; then
    # #514: the last attempt never got to work (goal_launch failed, or the lead exited non-zero in < MIN_RUN_SECS, e.g. an
    # auth error). That says nothing about the scope: np and snap stay as they were and the attempt counts toward
    # GOAL_MAX_LAUNCH_FAILS instead, which parks with its own note.
    lf=$((lf + 1)); echo "$lf" > "$PIPE/goal-$id.launchfails"; rm -f "$PIPE/goal-$id.launch-failed"
    slog "[goal] $id launch failure $lf/$GOAL_MAX_LAUNCH_FAILS"
    if [ "$lf" -ge "$GOAL_MAX_LAUNCH_FAILS" ]; then goal_park "$id" "$issue" launch; return 0; fi
  else
    [ "$lf" -eq 0 ] || echo 0 > "$PIPE/goal-$id.launchfails"   # the last attempt ran: the launch-failure streak is over
    if [ "$GE_TOTAL" -eq 0 ] || { [ -n "$old" ] && [ "$new" = "$old" ]; }; then np=$((np + 1)); else np=0; fi
    echo "$np" > "$PIPE/goal-$id.np"; echo "$new" > "$PIPE/goal-$id.snap"
    if [ "$np" -ge "$GOAL_MAX_NO_PROGRESS" ]; then goal_park "$id" "$issue"; return 0; fi
  fi

  [ -f "$PIPE/goal-$id.stopped" ] && return 0   # a stop that landed during the scope reads
  if goal_launch "$id" >/dev/null 2>&1; then
    echo "$((restarts + 1 - clean))" > "$PIPE/goal-$id.restarts"
    slog "[goal] $id launched pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null) restarts=$(cat "$PIPE/goal-$id.restarts") np=$np mem=$(mem_available_mb)MB"
    GOAL_CAN_LAUNCH=0   # one launch per tick
  else
    touch "$PIPE/goal-$id.launch-failed"   # #514: counted as a launch failure at the next decision, never as "no progress"
    goal_err "launch of $id failed"
  fi
}

# ---- goal queue (#320) ------------------------------------------------------------------------------------------
# deliver.sh register only enqueues (registry label goal-queued, st "queued", block host ""). The supervisor starts the
# lead of the next queued goal when it is that goal's turn and this host can take it. Everything is read from the
# registry (order, host_pref, state); $PIPE/goalqueue.json is only a prefilter the sync refreshes, never the authority:
# the start re-reads the registry, posts a claim on the registry issue and launches only if claim_winner names this host.

GOAL_QUEUE_FILE_NAME=goalqueue.json

# _GOAL_QUEUE_JQ: registry goals (array) -> {queued: [goals in queue order], candidate: goal | null}. Goals sort by the
# block's `order` (the registry issue number when absent), then by registry issue number. The candidate is the FIRST goal
# in that order that is not delivered / stopped / waiting on JP / held / skipped, provided it is queued: any earlier goal that is
# active or queued holds the line. A held goal does not (#514): it is parked with no lead running, so letting
# it hold the line stopped every approved goal behind it (~36 h with no delivery lead on either host). A skipped goal (unreadable
# registry entry, or a project scope that cannot be read) does not either (JP, 2026-11-19): it blocks nothing but itself.
_GOAL_QUEUE_JQ='def okey: [((.block.priority? // .block.order? // .issue) | if type == "number" then . else 1e12 end), .issue];
  def ekey: (.block.scope_project? // null) as $p | if ($p | type) == "object" then (((($p.owner // "") | tostring | ascii_downcase) + "_" + (($p.number // "") | tostring))) else null end;
  def errored: ekey as $k | $k != null and any(($ARGS.named.errored // [])[]; .key == $k);
  def skipped: .st == "unreadable" or errored;
  sort_by(okey) as $all
  | ($all | map(select(.st == "queued"))) as $q
  | ($all | map(select((.st == "delivered" or .st == "stopped" or .st == "waiting_jp" or .st == "held" or skipped) | not)) | first // null) as $f
  | {queued: $q, candidate: (if $f != null and $f.st == "queued" then $f else null end),
     errored: ($all | map(select(errored)) | map(ekey as $k | {id, issue, why: ([($ARGS.named.errored // [])[] | select(.key == $k) | .why][0] // "")})),
     recent: ($all | map(select(.st == "delivered" or .st == "stopped")) | sort_by(.closed_at // "") | reverse | .[:5]),
     open: ($all | map(select(.st == "active" or .st == "held" or .st == "waiting_jp")))}'

# _GOAL_QUEUE_SERIAL_JQ (GOAL_SERIAL=1): the same order and output, plus `slot` = the goal holding the one system-wide goal
# slot (the FIRST active goal in queue order, whatever host runs it) and `serial: true`. The candidate is the first queued goal
# (not cooling) while no goal holds the slot. A goal that cannot be read blocks NOTHING but itself (JP, 2026-11-19): a registry entry whose block
# cannot be read (`unreadable`) and a project goal whose scope read failed (`errored`, from the markers of _goal_scope_err_set) are skipped:
# they neither hold the slot nor stand in front of the candidate, every other goal goes on in the same order; both are listed (display only: the
# status page names them and the reason). Overlap safety between two LIVE goals sharing tickets is unchanged (deliver.sh check_overlap).
# With $fbfree (GOAL_SERIAL_FEEDBACK=0) a running feedback goal never holds the slot, but a queued one still waits for its turn like any goal.
# Needs --argjson fbfree and --argjson errored.
# #627: a goal that handed the slot off (block.deferred_at) sorts behind every other queued goal and is not a candidate
# again within $cool seconds (GOAL_CYCLE_SECS) of the hand-off: several idle goals cost one lead cycle each per cycle
# instead of rotating back-to-back. Needs --argjson now (epoch seconds) and --argjson cool.
_GOAL_QUEUE_SERIAL_JQ='def okey: [(if (.block.deferred_at? // "") != "" then 1 else 0 end), ((.block.priority? // .block.order? // .issue) | if type == "number" then . else 1e12 end), .issue];
  def exempt: $fbfree and (((.spec // "") | test(":feedback$")));
  def cooling: .st == "queued" and ((.block.deferred_at? // "") != "") and (((.block.deferred_at | try fromdateiso8601 catch 0) + $cool) > $now);
  def ekey: (.block.scope_project? // null) as $p | if ($p | type) == "object" then (((($p.owner // "") | tostring | ascii_downcase) + "_" + (($p.number // "") | tostring))) else null end;
  def errored: ekey as $k | $k != null and any(($ARGS.named.errored // [])[]; .key == $k);
  sort_by(okey) as $all
  | ($all | map(select(.st == "queued"))) as $q
  | ($all | map(select(.st == "active" and (exempt | not) and (errored | not))) | first // null) as $h
  | ($all | map(select(.st == "queued" and (cooling | not) and (errored | not))) | first // null) as $f
  | {queued: $q, candidate: (if $h == null then $f else null end), serial: true, slot: ($h.id // null),
     exempt: ($all | map(select(exempt)) | map(.id)),
     unreadable: ($all | map(select(.st == "unreadable")) | map({id, issue})),
     errored: ($all | map(select(errored)) | map(ekey as $k | {id, issue, why: ([($ARGS.named.errored // [])[] | select(.key == $k) | .why][0] // "")})),
     recent: ($all | map(select(.st == "delivered" or .st == "stopped")) | sort_by(.closed_at // "") | reverse | .[:5]),
     open: ($all | map(select(.st == "active" or .st == "held" or .st == "waiting_jp")))}'

# goal_serial — is the one-goal-at-a-time mode on (GOAL_SERIAL=1)?
goal_serial() { case "${GOAL_SERIAL:-1}" in 0|false|no|off) return 1 ;; esac; return 0; }

# _goal_queue_jq <filter suffix> — the queue jq for the current mode, applied to the registry JSON on stdin
_goal_queue_jq() {
  local fbfree=true cool=${GOAL_CYCLE_SECS:-1200}
  [ "${GOAL_SERIAL_FEEDBACK:-0}" = 1 ] && fbfree=false
  case "$cool" in ''|*[!0-9]*) cool=1200 ;; esac
  local errored; errored=$(_goal_errored_json)
  if goal_serial; then jq -c --argjson fbfree "$fbfree" --argjson now "$(date +%s)" --argjson cool "$cool" --argjson errored "$errored" "$_GOAL_QUEUE_SERIAL_JQ$1"
  else jq -c --argjson errored "$errored" "$_GOAL_QUEUE_JQ$1"; fi
}

# goal_slot_exempt <spec> — a goal that never holds or waits for the slot (a feedback goal while GOAL_SERIAL_FEEDBACK=0)
goal_slot_exempt() {
  [ "${GOAL_SERIAL_FEEDBACK:-0}" = 1 ] && return 1
  case "$1" in *:feedback) return 0 ;; esac
  return 1
}

# goal_slot_holder [fresh] -> the id of the goal holding the slot (empty: free). Reads the sync's goalqueue.json; with
# `fresh`, reads the registry instead and never falls back to the file. Exit 1 when the read fails (callers decide nothing).
goal_slot_holder() {
  local reg
  if [ "${1:-}" = fresh ]; then
    reg=$(_goal_registry_json 2>/dev/null) || return 1
    printf '%s' "$reg" | _goal_queue_jq ' | .slot // empty' 2>/dev/null | jq -r '. // empty' 2>/dev/null
    return "${PIPESTATUS[1]}"
  fi
  [ -f "$PIPE/$GOAL_QUEUE_FILE_NAME" ] || return 1
  jq -r '.slot // empty' "$PIPE/$GOAL_QUEUE_FILE_NAME" 2>/dev/null || return 1
}

# _goal_reg_issue_st <registry issue> -> its state word (queued, held, waiting_jp, active, ...) read from the single issue
# (not the list endpoint), so a write just made is seen. Exit 1 when unreadable.
_goal_reg_issue_st() {
  local one
  one=$(gh api "repos/$GOAL_REGISTRY_REPO/issues/$1" 2>/dev/null) || return 1
  printf '%s' "$one" | _goal_issue_to_goal 2>/dev/null | jq -r '.st // empty' 2>/dev/null
}

# _goal_drop_local <id> — remove the goal's local cache and state files, keeping its lead log (goal-<id>.log)
_goal_drop_local() {
  local f
  for f in "$PIPE"/goal-"$1".*; do
    [ -e "$f" ] || continue
    case "$f" in "$PIPE/goal-$1.log") ;; *) rm -f "$f" ;; esac
  done
}

# goal_requeue <id> <issue> <why> (GOAL_SERIAL=1) — put a goal whose lead is not running back in the queue: block host
# cleared, goal-queued on, goal-held / goal-waiting-jp off, local cache and state dropped (the lead log is kept). The queue
# then starts it again in priority order, through the same claim as any queued goal. Exit 1 (nothing local touched) when
# a registry write fails or the issue does not read "queued" afterwards; the next decision retries.
goal_requeue() {
  local id=$1 issue=$2 why=$3 defer=${4:-} icnt=${5:-} isnap=${6:-} g g2
  g=$(_goal_find "$id" 2>/dev/null) || { goal_err "cannot read the registry to return $id to the queue"; return 1; }
  [ "$(printf '%s' "$g" | jq -r .issue)" = "$issue" ] || { goal_err "$id: registry issue changed under it; not returned to the queue"; return 1; }
  if [ -n "$defer" ]; then   # #627: handed the slot over: sorts behind the goals already queued; $5/$6 = consecutive idle hand-offs + the scope snapshot they were counted against
    g2=$(printf '%s' "$g" | jq -c --arg d "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg c "$icnt" --arg s "$isnap" \
      '.block.host = "" | .host = "" | .block.deferred_at = $d | if $c != "" then .block.idle_handoffs = ($c | tonumber) | .block.idle_snap = $s else . end')
  else g2=$(printf '%s' "$g" | jq -c '.block.host = "" | .host = ""'); fi
  _goal_patch_body "$issue" "$(_goal_queue_body "$g2")" >/dev/null 2>&1 || { goal_err "cannot return $id to the queue (registry write)"; return 1; }
  _goal_label_add "$issue" goal-queued || { goal_err "cannot label $id goal-queued"; return 1; }
  _goal_label_del "$issue" goal-held; _goal_label_del "$issue" goal-waiting-jp
  # the label deletes swallow errors: only drop the local state once the registry itself reads "queued". Otherwise the
  # cache stays, this host keeps owning the goal and the next decision retries (every step above is idempotent).
  if [ "$(_goal_reg_issue_st "$issue")" != queued ]; then
    goal_err "$id: the registry does not read queued after the requeue writes; retrying at the next decision"; return 1
  fi
  _goal_drop_local "$id"   # callers only requeue a goal whose lead is not running; nothing is killed here
  slog "[goal] $id returned to the queue — $why (GOAL_SERIAL=1)"
  report_status_async "goal"
  return 0
}

# goal_slot_scope_save <registry json> (GOAL_SERIAL=1, from goal_sync) — the open tickets of the slot holder, one
# lower-case canonical owner/repo#N per line, in $PIPE/goal-slot-scope (first line: the holder's id). Step 5 dispatches
# these on a host where the holder's lead is not live, even with SHARED_DISPATCH_ENABLED=0, so the one goal uses both
# machines. Not written (file removed) when there is no holder, the holder is confined to the other host, or its scope
# cannot be read: no spread rather than a wrong one.
goal_slot_scope_save() {
  local f="$PIPE/goal-slot-scope" h id spec hosts repos rows out r c
  h=$(printf '%s' "$1" | _goal_queue_jq ' | .slot as $s | if $s == null then empty else (.open[] | select(.id == $s)) end' 2>/dev/null | head -1)
  if [ -z "$h" ]; then rm -f "$f"; return 0; fi
  id=$(printf '%s' "$h" | jq -r .id); spec=$(printf '%s' "$h" | jq -r .spec)
  hosts=$(printf '%s' "$h" | jq -r '.block.hosts? // "both"'); repos=$(printf '%s' "$h" | jq -r '(.block.repos? // []) | join(",")')
  if [ "$hosts" = mac ] || [ "$hosts" = vm ]; then [ "$hosts" = "$(goal_role)" ] || { rm -f "$f"; return 0; }; fi
  rows=$(_goal_scope_rows "$spec" "$id" "$repos" 2>/dev/null) || { rm -f "$f"; goal_err "cannot read the scope of the slot goal $id; no cross-host spread until the next sync"; return 0; }
  out="$id"
  for r in $(printf '%s\n' "$rows" | awk -F'\t' '$2 == "open" { print $1 }'); do
    c=$(_goal_rest_slug "${r%%#*}")
    out="$out
$(printf '%s#%s' "$c" "${r##*#}" | tr '[:upper:]' '[:lower:]')"
  done
  printf '%s\n' "$out" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" || { rm -f "$f.tmp" "$f"; goal_err "cannot write the slot scope"; }
  return 0
}

# goal_slot_spread_nums <owner/repo> -> JSON array of that repo's ticket numbers step 5 may dispatch for the slot goal ([]
# when off, none, or the holder's lead is live on this host: then the lead dispatches them itself).
goal_slot_spread_nums() {
  local f="$PIPE/goal-slot-scope" id pid r m
  goal_serial && [ -s "$f" ] || { echo '[]'; return 0; }
  id=$(head -1 "$f"); pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo '[]'; return 0; fi
  # the list is from the last sync: older than two sync periods, or its goal no longer holding the slot (stopped, parked,
  # delivered, waiting on JP since), and nothing is spread. The holder is re-read from the registry once per tick.
  m=$(file_mtime "$f"); [ -n "$m" ] && [ $(( $(date +%s) - m )) -le $(( 2 * GOAL_SYNC_SECS + 120 )) ] || { echo '[]'; return 0; }
  if [ -z "${GOAL_SPREAD_HOLDER+x}" ]; then GOAL_SPREAD_HOLDER=$(goal_slot_holder fresh 2>/dev/null) || GOAL_SPREAD_HOLDER=""; fi
  [ -n "$GOAL_SPREAD_HOLDER" ] && [ "$GOAL_SPREAD_HOLDER" = "$id" ] || { echo '[]'; return 0; }
  r=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  tail -n +2 "$f" | awk -F'#' -v r="$r" '$1 == r { print $2 }' | jq -Rsc 'split("\n") | map(select(test("^[0-9]+$")) | tonumber)'
}

# goal_queue_save <registry json> — the sync's prefilter and the status page's queue view (id, issue, title/spec, order,
# host_pref, label per queued goal, in queue order; plus the 5 most recently closed goals as `recent`). Best effort: a write failure is only an error row.
goal_queue_save() {
  local f="$PIPE/$GOAL_QUEUE_FILE_NAME" v
  v=$(printf '%s' "$1" | _goal_queue_jq '
    | (if .serial then {serial: true, slot: .slot, exempt: (.exempt // []), unreadable: (.unreadable // [])} else {} end) + {at: (now | floor), errored: (.errored // []),
       candidate: (.candidate.id // null),
       recent: (.recent | map({id, issue, spec, name: (.name // ""), title: (.block.title // ""), label: (.block.label // ""), repos: (.block.repos // []), st, closed_at, priority: (.block.priority? // null), project_url: (.block.project?.url? // .block.scope_project?.url? // "")})),
       open: (.open | map({id, issue, spec, name: (.name // ""), title: (.block.title // ""), label: (.block.label // ""), repos: (.block.repos // []),
                           st, host: (.host // ""), priority: (.block.priority? // null), hosts: (.block.hosts? // "both"), host_pref: (.block.host_pref // ""), project_url: (.block.project?.url? // .block.scope_project?.url? // "")})),
       queued: (.queued | map({id, issue, spec, name: (.name // ""), title: (.block.title // ""), label: (.block.label // ""), priority: (.block.priority? // null),
                               repos: (.block.repos // []), order: (.block.order? // .issue), host_pref: (.block.host_pref // ""),
                               hosts: (.block.hosts? // "both"), project_url: (.block.project?.url? // .block.scope_project?.url? // ""),
                               deferred: (.block.deferred_at? // "")}))}' 2>/dev/null) \
    || { goal_err "cannot compute the goal queue"; return 0; }
  mkdir -p "$PIPE" 2>/dev/null
  printf '%s\n' "$v" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" || { rm -f "$f.tmp"; goal_err "cannot write the goal queue cache"; }
  return 0
}

# goal_queue_derive <registry json> — display only: the registry state of a live goal is "active" until its lead writes
# goal-waiting-jp, and a goal with no lead running (re-pinned, between cycles) never gets that. For each open "active"
# goal whose lead is not alive on this host, read the tickets (goal_eval: the same marker rules the lead's own mirror uses)
# and, when none is progressable and at least one waits on JP, add needs_jp {waiting, active, total} to its row in
# goalqueue.json; build-runs-json.py shows such a goal as waiting on JP. Needs the supervisor's latest_marker; best effort.
goal_queue_derive() {
  local f="$PIPE/$GOAL_QUEUE_FILE_NAME" ids g id spec pid out="{}" tmp
  declare -F latest_marker >/dev/null 2>&1 || return 0
  [ -f "$f" ] || return 0
  ids=$(printf '%s' "$1" | jq -c '.[] | select(.st == "active") | {id, spec, granted: (.block.granted // [])}' 2>/dev/null) || return 0
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    id=$(printf '%s' "$g" | jq -r '.id // empty'); spec=$(printf '%s' "$g" | jq -r '.spec // empty')
    [ -n "$id" ] && [ -n "$spec" ] || continue
    pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then continue; fi   # a live lead mirrors its own state
    goal_eval "$id" "$spec" "" "$(printf '%s' "$g" | jq -c '.granted // []')" || continue   # empty scope falls back to the granted list inside goal_eval
    [ "$GE_TOTAL" -gt 0 ] && [ "$GE_WAITING" -gt 0 ] || continue
    out=$(printf '%s' "$out" | jq -c --arg id "$id" --argjson w "$GE_WAITING" --argjson a "$GE_ACTIVE" --argjson t "$GE_TOTAL" \
      '. + {($id): {waiting: $w, active: $a, total: $t}}') || continue
  done <<< "$ids"
  tmp="$f.tmp"
  jq -c --argjson d "$out" '.open |= map(. + (if $d[.id] then {needs_jp: $d[.id]} else {} end))' "$f" > "$tmp" 2>/dev/null \
    && mv "$tmp" "$f" || { rm -f "$tmp"; goal_err "cannot record the JP-gate evidence of the open goals"; }
  return 0
}

# goal_next_priority — 1 + the highest priority among the live (not delivered / stopped) registry goals; 1 when none has one.
# Priority 1 starts first; the block's `priority` (set by deliver.sh register --priority / deliver.sh priority) outranks `order`.
goal_next_priority() {
  local j
  j=$(_goal_registry_json) || return 1
  printf '%s' "$j" | jq -r '[.[] | select(.st != "delivered" and .st != "stopped") | (.block.priority? // empty) | select(type == "number")] | ((max // 0) + 1)'
}

# goal_is_mac — the laptop (battery rules, VM-first). Same test as power_ok.
goal_is_mac() { [ "$(uname)" = "Darwin" ]; }

# goal_role — this host's role for a goal's `hosts` field: mac or vm.
goal_role() { if goal_is_mac; then echo mac; else echo vm; fi; }

# goal_foreign_labels — labels of open goals whose `hosts` restricts their tickets to the OTHER host (hosts: mac|vm). A goal with
# `hosts: both` (the default, also when the field is absent) has its tickets dispatched by whichever host is free: the lead's host
# through the lead, the other host through step 5, and the claim comment keeps any ticket from running on both.
goal_foreign_labels() {
  jq -r --arg r "$(goal_role)" '.open[]? | select((.hosts // "both") as $h | ($h == "mac" or $h == "vm") and $h != $r) | (.label // empty)' \
    "$PIPE/$GOAL_QUEUE_FILE_NAME" 2>/dev/null
}

# goal_live_labels — the goal labels (cross-repo goals, #319) whose delivery lead is alive on THIS host, one per line.
goal_live_labels() {
  local f id h pid l
  for f in "$PIPE"/goal-*.json; do
    [ -e "$f" ] || break
    id=$(basename "$f" .json); id=${id#goal-}
    h=$(jq -r '(.host // "") | ascii_downcase' "$f" 2>/dev/null)
    [ "$h" = "$(pipeline_host)" ] || continue
    [ -f "$PIPE/goal-$id.stopped" ] && continue
    pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || continue
    l=$(jq -r '.label // empty' "$f" 2>/dev/null)
    [ -z "$l" ] || printf '%s\n' "$l"
  done
}

# goal_queued_labels — the goal labels of goals still waiting in the queue (from the sync's goalqueue.json prefilter), one per
# line. Their tickets must not start before the goal does (JP 2026-10-17).
goal_queued_labels() {
  jq -r '.queued[]? | (.label // empty)' "$PIPE/$GOAL_QUEUE_FILE_NAME" 2>/dev/null
}

# _goal_queue_wait <id> — bumps and prints the number of consecutive ticks this host has seen <id> next in line and still
# unclaimed (reset by _goal_queue_wait_reset whenever it is not).
_goal_queue_wait() {
  local f="$PIPE/goalq-wait" cur_id cur_n
  read -r cur_id cur_n < "$f" 2>/dev/null || { cur_id=""; cur_n=0; }
  case "$cur_n" in ''|*[!0-9]*) cur_n=0 ;; esac
  if [ "$cur_id" = "$1" ]; then cur_n=$((cur_n + 1)); else cur_n=1; fi
  printf '%s %s\n' "$1" "$cur_n" > "$f" 2>/dev/null
  printf '%s\n' "$cur_n"
}
_goal_queue_wait_reset() { rm -f "$PIPE/goalq-wait"; }

_goal_queue_body() {  # <goal json with the new block> -> the registry issue body for that block
  local g=$1 block date
  block=$(printf '%s' "$g" | jq -c '.block')
  if [ "$(printf '%s' "$block" | jq -r '(.v // 1)')" = 2 ]; then
    date=$(printf '%s' "$block" | jq -r '(.granted_at // empty)'); [ -n "$date" ] || date=$(date -u +%F)
    goal_body_v2 "$block" "$date"
  else
    printf 'Goal: %s\n\n```json\n%s\n```\n' "$(printf '%s' "$g" | jq -r .spec)" "$block"
  fi
}

# goal_queue_fail <registry issue> <id> <message> — a failed start attempt: the error row (goal_err), no new attempt within the
# claim window, and one #engineering alert per goal through the existing notify_engineering path (no new webhook). The alert
# carries the release (checkout SHA) and the goal id only.
goal_queue_fail() {
  goal_err "$3"
  date +%s > "$PIPE/goalq-lost-$2" 2>/dev/null
  if [ ! -e "$PIPE/goalq-alerted-$2" ]; then
    : > "$PIPE/goalq-alerted-$2" 2>/dev/null
    command -v notify_engineering >/dev/null 2>&1 \
      && notify_engineering "$1" ":warning:" "Goal queue: $3 (goal $2, release $(goal_release))" "$GOAL_REGISTRY_REPO" || true
  fi
  return 0
}

# _goal_confined_here <goal json> — the goal may run only on this host (host_pref names it, or hosts is this machine's role)
_goal_confined_here() {
  printf '%s' "$1" | jq -e --arg h "$GOAL_THIS_HOST" --arg r "$(goal_role)" \
    '((.block.host_pref // "") | ascii_downcase) == $h or (.block.hosts // "both") == $r' >/dev/null 2>&1
}

# _goal_queue_unhold — a queued goal held because only this host may run it and its repo is not in DISPATCH_REPOS here
# goes back to the queue once this host can start it, or once it is confined to no host (same writes as deliver.sh resume)
_goal_queue_unhold() {
  local e g issue id
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    g=$(printf '%s' "$e" | jq -c '{id, issue, spec, block: {repos, host_pref, hosts}}')
    if _goal_confined_here "$g"; then _goal_checkout "$(_goal_primary_repo "$g")" >/dev/null 2>&1 || continue
    else printf '%s' "$g" | jq -e '(.block.host_pref // "") == "" and (.block.hosts // "both") == "both"' >/dev/null 2>&1 || continue; fi
    id=$(printf '%s' "$g" | jq -r .id); issue=$(printf '%s' "$g" | jq -r .issue)
    _goal_label_add "$issue" goal-queued || { goal_err "cannot return $id to the queue (label goal-queued)"; continue; }
    _goal_label_del "$issue" goal-held
    _goal_note "$issue" "**[deliver] NOTE** unheld: this host can start it now; back in the queue" || goal_err "cannot post the unheld note of $id"
    rm -f "$PIPE/goalq-lost-$id" "$PIPE/goalq-alerted-$id"
    slog "[goal] $id unheld — startable here again; back in the queue"
  done <<< "$(jq -c '.open[]? | select(.st == "held" and (.host // "") == "")' "$PIPE/$GOAL_QUEUE_FILE_NAME" 2>/dev/null)"
  return 0
}

# goal_queue_step — called from goal_step once per tick, after the live goals were ticked.
goal_queue_step() {
  local qf="$PIPE/$GOAL_QUEUE_FILE_NAME" cand pin hosts n fresh g id issue winner rc ts lost now g2 body why ref
  rm -f "$PIPE/goal-paused"
  [ -f "$qf" ] || return 0
  _goal_queue_unhold
  cand=$(jq -r '.candidate // empty' "$qf" 2>/dev/null)
  if [ -z "$cand" ]; then _goal_queue_wait_reset; return 0; fi
  pin=$(jq -r --arg c "$cand" '[.queued[] | select(.id == $c)][0].host_pref // "" | ascii_downcase' "$qf" 2>/dev/null)
  if [ -f "$PIPE/goal-$cand.stopped" ]; then _goal_queue_wait_reset; return 0; fi
  # pinned goals run only on their host; unpinned ones are VM-first: the Mac waits two ticks for the VM to take it
  hosts=$(jq -r --arg c "$cand" '[.queued[] | select(.id == $c)][0].hosts // "both"' "$qf" 2>/dev/null)
  if [ "$hosts" = mac ] || [ "$hosts" = vm ]; then   # hosts: mac|vm confines the whole goal (lead and tickets) to that machine
    [ "$hosts" = "$(goal_role)" ] || { _goal_queue_wait_reset; return 0; }
  fi
  if [ -n "$pin" ]; then
    [ "$pin" = "$GOAL_THIS_HOST" ] || { _goal_queue_wait_reset; return 0; }
  elif [ "$hosts" = mac ] || [ "$hosts" = vm ]; then
    :
  elif goal_is_mac; then
    n=$(_goal_queue_wait "$cand")
    [ "$n" -ge 2 ] || return 0
  fi
  # capacity: a free goal slot, memory above the floor, AC power on the Mac (GOAL_CAN_LAUNCH folds the three together)
  if [ "$GOAL_CAN_LAUNCH" -ne 1 ]; then
    if goal_is_mac && ! power_ok && [ "$(mem_available_mb)" -ge "$MEM_FLOOR_MB" ] 2>/dev/null && [ "$GOAL_LIVE" -lt "$MAX_GOALS" ]; then
      echo "Mac on battery" > "$PIPE/goal-paused"
    fi
    return 0
  fi
  # a failed or lost attempt is not repeated within the claim window (no claim comment spam on the registry issue)
  now=$(date +%s)
  lost=$(cat "$PIPE/goalq-lost-$cand" 2>/dev/null); case "$lost" in ''|*[!0-9]*) lost=0 ;; esac
  [ $((now - lost)) -ge "${CLAIM_WINDOW_SECS:-600}" ] || return 0

  # the registry is the authority: re-read it, and start only if this goal is still the queued candidate
  fresh=$(_goal_registry_json) || { goal_err "cannot read the goal registry to start $cand"; return 0; }
  g=$(printf '%s' "$fresh" | _goal_queue_jq ' | .candidate // empty')
  if [ -z "$g" ] || [ "$(printf '%s' "$g" | jq -r .id)" != "$cand" ]; then
    goal_queue_save "$fresh"; _goal_queue_wait_reset; return 0
  fi
  id=$cand; issue=$(printf '%s' "$g" | jq -r .issue)
  [ -f "$PIPE/goal-$id.stopped" ] && return 0
  # a project goal whose scope cannot be read is skipped, not started and not allowed to hold the line: the read leaves its marker, the queue is
  # recomputed without it and the next queued goal is the candidate on the next tick (JP, 2026-11-19). --meta reads one item only.
  ref=$(printf '%s' "$g" | jq -r '(.block.scope_project? // empty) | select(type == "object") | "\(.owner)/\(.number)"' 2>/dev/null)
  if [ -n "$ref" ] && ! _goal_proj_read "$ref" --meta >/dev/null 2>&1; then
    slog "[goal] $id — its project scope cannot be read; skipped, other queued goals go on (see the error above)"
    goal_queue_save "$fresh"; _goal_queue_wait_reset; return 0
  fi
  # GOAL_SERIAL=1: never a second lead for one goal (its lead is already alive here)
  if goal_serial && kill -0 "$(cat "$PIPE/goal-$id.pid" 2>/dev/null)" 2>/dev/null; then
    goal_err "$id is queued in the registry but its lead is alive here; not starting a second one"; return 0
  fi
  if ! _goal_checkout "$(_goal_primary_repo "$g")" >/dev/null 2>&1; then
    _goal_confined_here "$g" || { goal_err "$id: its repo is not in DISPATCH_REPOS on this host"; return 0; }
    # only this host may run it and it cannot: held (goal-queued kept), else it holds the serial queue for every goal behind it (2026-11-07 deadlock)
    why="only $GOAL_THIS_HOST may run it and its repo $(_goal_primary_repo "$g") is not in DISPATCH_REPOS there"
    _goal_label_add "$issue" goal-held || { goal_queue_fail "$issue" "$id" "cannot hold $id ($why)"; return 0; }
    _goal_note "$issue" "**[deliver] NOTE** held: $why" || goal_err "cannot post the held note of $id"
    goal_queue_fail "$issue" "$id" "$id held: $why"
    report_status_async "held"
    return 0
  fi

  # two-host race: post a claim on the registry issue and go on only if claim_winner names this host
  ts=$(date -u +%FT%TZ)
  _goal_note "$issue" "**[supervisor] NOTE** claim: $GOAL_THIS_HOST $ts" || { goal_queue_fail "$issue" "$id" "cannot post the start claim of $id"; return 0; }
  sleep "${CLAIM_SETTLE_SECS:-15}"
  winner=$(claim_winner "$_GOAL_LIB_DIR" "$issue" "$GOAL_REGISTRY_REPO") \
    || { goal_queue_fail "$issue" "$id" "cannot read the start claims of $id"; return 0; }
  if [ "$winner" != "$GOAL_THIS_HOST" ]; then
    slog "[goal] $id — lost the start claim to ${winner:-?}"
    echo "$now" > "$PIPE/goalq-lost-$id"
    return 0
  fi
  [ -f "$PIPE/goal-$id.stopped" ] && return 0
  # GOAL_SERIAL=1: the claim only settles the race for THIS goal. Re-read the registry once more: if another goal took the
  # slot during the settle wait (a hand launch on either host), this goal stays queued.
  if goal_serial; then
    fresh=$(_goal_registry_json) || { goal_queue_fail "$issue" "$id" "cannot re-read the goal registry before starting $id"; return 0; }
    if [ "$(printf '%s' "$fresh" | _goal_queue_jq ' | .candidate.id // empty' 2>/dev/null | jq -r '. // empty' 2>/dev/null)" != "$id" ]; then
      slog "[goal] $id — won the start claim but the goal slot is no longer free; stays queued"
      echo "$now" > "$PIPE/goalq-lost-$id"
      goal_queue_save "$fresh"
      return 0
    fi
  fi

  # won: pin the goal here (block host), leave the queue, write the cache and launch
  g2=$(printf '%s' "$g" | jq -c --arg h "$GOAL_THIS_HOST" '.block.host = $h | .host = $h | del(.block.deferred_at)')
  body=$(_goal_queue_body "$g2")
  _goal_patch_body "$issue" "$body" >/dev/null 2>&1 || { goal_queue_fail "$issue" "$id" "cannot pin $id to $GOAL_THIS_HOST on the registry issue"; return 0; }
  _goal_label_del "$issue" goal-queued
  # GOAL_SERIAL=1: a goal-queued label that survived its (error-swallowing) delete would make this goal the candidate
  # again next tick, and this host's own earlier claim would win again: launch only once the registry reads it started.
  if goal_serial && [ "$(_goal_reg_issue_st "$issue")" = queued ]; then
    goal_queue_fail "$issue" "$id" "cannot take $id out of the queue (goal-queued label still set); not started"; return 0
  fi
  printf '%s' "$g2" | jq -c --argjson n "$issue" '.block + {issue: $n}' > "$PIPE/goal-$id.json" 2>/dev/null \
    || { goal_err "cannot write the cache of $id"; return 0; }
  mkdir -p "$LOGDIR/goals" 2>/dev/null
  if goal_launch "$id" "$g2" >/dev/null 2>&1; then
    slog "[goal] $id started from the queue on $GOAL_THIS_HOST (issue #$issue) pid=$(cat "$PIPE/goal-$id.pid" 2>/dev/null) mem=$(mem_available_mb)MB"
    GOAL_CAN_LAUNCH=0; GOAL_LIVE=$((GOAL_LIVE + 1))
    _goal_queue_wait_reset
    rm -f "$PIPE/goalq-alerted-$id" "$PIPE/goalq-lost-$id"
    report_status_async "goal"
  else
    goal_queue_fail "$issue" "$id" "launch of $id from the queue failed"
    # back to the queue: unpin, re-label, drop the cache
    rc=0
    _goal_patch_body "$issue" "$(_goal_queue_body "$g")" >/dev/null 2>&1 || rc=1
    _goal_label_add "$issue" goal-queued || rc=1
    [ "$rc" -eq 0 ] || goal_err "cannot put $id back in the queue"
    rm -f "$PIPE"/goal-"$id".*
  fi
  return 0
}

# goal_fb_adopt_blockers (#566, code path) — the supervisor, not the lead's LLM, adopts a goal-less blocker into the staff-feedback
# goal: for each repo with a live owner/repo:feedback goal, an open ticket that (a) already carries agent-go, (b) lacks user-feedback and
# is covered by no other live goal and no stopped hold (_goal_fb_covered), (c) carries no agent-stop/agent-hold/jp-hold/on-hold label, and
# (d) blocks an open in-scope ticket gets the user-feedback label (nothing else changes). "Blocks" = the in-scope ticket's body has a
# `Depends on` / `merge-gate` / `blocked by` line whose FIRST #N is that ticket (a PR number or another repo's ref never matches, #573),
# or its latest `[delivery-lead]`/`[deployer]` BLOCKED comment names it. Idempotent (a labelled ticket is in scope, so skipped); at most
# GOAL_ADOPT_MAX (5) adoptions per call; never Business-Intelligence; fails closed (no adoption) on any unreadable read. One issue list
# per repo plus one comment read per open in-scope ticket (max 30), all through the gh-budget wrapper (class normal). Prints the
# adoption count. The caller throttles it (supervisor: every 5 min).
_goal_ensure_label_in() { gh api -X POST "repos/$1/labels" -f "name=$2" >/dev/null 2>&1 || true; }   # <repo slug> <label>: create when missing (422 already exists is fine)
goal_fb_adopt_blockers() {
  local reg specs spec repo crepo cov js ins n cand body cm deps d blk adopted=0 max="${GOAL_ADOPT_MAX:-5}" kind seen=" " cnt
  local fb="${LABEL_FEEDBACK:-user-feedback}"
  reg=$(_goal_registry_json) || { echo 0; return 0; }
  specs=$(printf '%s' "$reg" | jq -r '.[] | select(.st == "queued" or .st == "active" or .st == "held" or .st == "waiting_jp") | .spec // empty' 2>/dev/null | sort -u)
  for spec in $specs; do
    [ "$adopted" -lt "$max" ] || break
    IFS=$'\t' read -r repo kind _ <<< "$(goal_parse "$spec" 2>/dev/null || true)"
    [ "$kind" = fb ] || continue
    _goal_is_bi "$repo" && continue
    case "$seen" in *" $repo "*) continue ;; esac; seen="$seen$repo "
    crepo=$(_goal_rest_slug "$repo")
    cov=$(_goal_fb_covered "$repo") || continue
    js=$(_goal_get_all "repos/$crepo/issues?state=open&per_page=100") || continue
    cov=$(printf '%s\n' "$cov" | jq -Rsc 'split("\n") | map(select(. != "") | tonumber)')
    ins=$(printf '%s' "$js" | jq -r --arg fb "$fb" --argjson cov "$cov" '.[] | select(has("pull_request") | not)
      | select(.number as $n | any($cov[]; . == $n) | not) | select(any(.labels[]; .name == $fb)) | .number' 2>/dev/null) || continue
    [ -n "$ins" ] || continue
    cand=$(printf '%s' "$js" | jq -r --arg fb "$fb" --argjson cov "$cov" '.[] | select(has("pull_request") | not)
      | select(.number as $n | any($cov[]; . == $n) | not)
      | ([.labels[].name]) as $l | select(($l | index("agent-go")) and ($l | index($fb) | not))
      | select(($l | map(select(. == "agent-stop" or . == "agent-hold" or . == "jp-hold" or . == "on-hold")) | length) == 0) | .number' 2>/dev/null) || continue
    [ -n "$cand" ] || continue
    # depth 1 only (#566): a ticket this function adopted carries the adopted-blocker label (set in the same call as user-feedback, so it
    # holds across hosts) and is never scanned for blockers of its own, so one false match cannot chain.
    # at most 30 tickets read per pass; the window rotates every 5 minutes so the same first 30 are not always the ones read
    ins=$(printf '%s\n' "$ins" | awk -v r="$(( $(date +%s) / 300 ))" '{a[NR]=$0} END{for(i=0;i<NR;i++) print a[(i+r)%NR+1]}')
    cnt=0
    for n in $ins; do
      printf '%s' "$js" | jq -e --argjson n "$n" '.[] | select(.number == $n) | any(.labels[]; .name == "adopted-blocker")' >/dev/null 2>&1 && continue
      cnt=$((cnt + 1)); [ "$cnt" -le 30 ] || break
      # body: a line that STARTS with the keyword, then only optional ':'/spaces, then a bare #N (first one only)
      deps=$(printf '%s' "$js" | jq -r --argjson n "$n" '.[] | select(.number == $n) | .body // "" | split("\n")[]
        | capture("^\\s*(?:[-*]\\s+)?(?:\\[[ xX]\\]\\s+)?[*_]*(?:depends on|merge-gate|blocked by)[*_\\s:]*#(?<n>[0-9]+)"; "i") | .n' 2>/dev/null) || continue
      # any read failure: nothing is adopted for this ticket (fail closed)
      cm=$(_goal_get_all "repos/$crepo/issues/$n/comments?per_page=100" 2>/dev/null) || continue
      # latest [delivery-lead]/[deployer] BLOCKED comment: only its `Blocked on:` line is read, bare #N refs only (no owner/repo#N)
      blk=$(printf '%s' "$cm" | jq -r '[.[] | select((.body // "") | split("\n")[0] | test("^\\*\\*\\[(delivery-lead|deployer)\\] BLOCKED"))] | last | .body // ""
        | split("\n")[] | select(test("^Blocked on:"))
        | capture("(?:dependency|merge-gate)(?:dependency|merge-gate|[\\s:\\-\u2014\u2013])*#(?<n>[0-9]+)"; "i") | .n' 2>/dev/null) || continue
      for d in $deps $blk; do
        [ "$d" != "$n" ] || continue
        printf '%s\n' "$cand" | grep -qx -- "$d" || continue
        case "$seen" in *" $repo#$d "*) continue ;; esac
        [ "$adopted" -lt "$max" ] || break 2
        _goal_ensure_label_in "$crepo" adopted-blocker
        if gh api -X POST "repos/$crepo/issues/$d/labels" -f "labels[]=$fb" -f "labels[]=adopted-blocker" >/dev/null 2>&1; then
          seen="$seen$repo#$d "; adopted=$((adopted + 1))
          if type slog >/dev/null 2>&1; then slog "[adopt] #$d adopted into the feedback goal: blocker of #$n"; else echo "[adopt] #$d adopted into the feedback goal: blocker of #$n" >&2; fi
        fi
      done
    done
  done
  echo "$adopted"
}

goal_step() {
  local last now f id h live=0
  GOAL_THIS_HOST=$(pipeline_host)
  now=$(date +%s)
  last=$(cat "$PIPE/goal-sync.last" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -ge "$GOAL_SYNC_SECS" ]; then
    GOAL_SYNC_DUE=1
    goal_sync
    # #796: stamped AFTER the sync, not before: a tick stopped mid-sync (the watchdog's hard stop) must leave the stamp old so the next
    # tick syncs again, instead of a fresh stamp over a stale goalqueue.json. A sync that fails normally still stamps (throttled as before).
    echo "$now" > "$PIPE/goal-sync.last"
  fi
  GOAL_OWNED=""
  for f in "$PIPE"/goal-*.json; do
    [ -e "$f" ] || break
    id=$(basename "$f" .json); id=${id#goal-}
    h=$(jq -r '(.host // "") | ascii_downcase' "$f" 2>/dev/null)
    [ "$h" = "$GOAL_THIS_HOST" ] || continue
    GOAL_OWNED="$GOAL_OWNED $id"
    [ -f "$PIPE/goal-$id.stopped" ] && continue
    if kill -0 "$(cat "$PIPE/goal-$id.pid" 2>/dev/null)" 2>/dev/null; then live=$((live + 1)); fi
  done
  GOAL_CAN_LAUNCH=1
  power_ok || GOAL_CAN_LAUNCH=0
  [ "$(mem_available_mb)" -ge "$MEM_FLOOR_MB" ] 2>/dev/null || GOAL_CAN_LAUNCH=0
  [ "$live" -lt "$MAX_GOALS" ] || GOAL_CAN_LAUNCH=0
  GOAL_LIVE=$live
  for id in $GOAL_OWNED; do goal_tick_one "$id"; done
  goal_queue_step
}

# per-goal GitHub Project mirror: the only file that calls `gh project` / GraphQL (needs the `project` scope; skipped without it)
. "$_GOAL_LIB_DIR/goal-project.sh"
