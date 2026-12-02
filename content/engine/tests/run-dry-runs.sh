#!/bin/bash
# content/engine/tests/run-dry-runs.sh <brand> [--capture] [--legacy-layout] [--keep]
#
# Runs every dry-run of one brand against its hermetic fixtures and diffs the normalised output with
# tests/golden/<brand>/<case>.out. No network, no secrets, no sibling clones: each case gets a fresh
# fixture HOME (tests/fixtures/<brand>/home copied into a temp dir) plus a site git repo built from
# tests/fixtures/<brand>/site at the path cases.sh names (SITE_REL), with refs/remotes/origin/main set
# by `git update-ref` and no remote configured, so `git fetch` fails the same way every time and the
# gate reads the local origin/main.
#
#   --capture        write the goldens instead of comparing (first capture only: goldens under
#                    golden/benjis/ are never re-baselined, see issue #873 AC 5.1)
#   --legacy-layout  also place the engine files under the fixture HOME's scripts/ dir with their
#                    pre-#873 names, as install.sh does (the pre-#873 engine looked its siblings up there),
#                    and run the weekly and social cases THROUGH those symlinks ($RUN_BLOG, $RUN_SOCIAL):
#                    the outputs must match the same goldens byte for byte (AC 1.5)
#   --keep           keep the temp dir and print its path
#
# Normalisation: the fixture HOME path -> <HOME>, the temp dir -> <WORK>, the repo path -> <REPO>,
# wall-clock ISO-8601 stamps (a line-leading `YYYY-MM-DDTHH:MM:SSZ ` and the "generated_at" value)
# -> <TS>. Computed timestamps such as Buffer dueAt values are kept, so slot changes show as a diff.
# check.mjs needs gray-matter: CHECK_NODE_MODULES=<dir> must point at a node_modules holding it.
# Each .out ends with "exit=<code>". Exit 0 = every case matches, 1 = a diff, 2 = usage/setup error.
# Every case runs from an empty, unrelated temp dir (not the engine, the repo or the fixture HOME).
set -u
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ENGINE=$(dirname "$HERE")
REPO=$(cd "$ENGINE/../.." && pwd)
BRAND=${1:-}
shift || true
CAPTURE=0; LEGACY=0; KEEP=0
for a in "$@"; do
  case "$a" in
    --capture) CAPTURE=1 ;;
    --legacy-layout) LEGACY=1 ;;
    --keep) KEEP=1 ;;
    *) echo "unknown flag $a" >&2; exit 2 ;;
  esac
done
LABEL=""; [ "$LEGACY" = 1 ] && LABEL=" (legacy layout)"
FXD=$HERE/fixtures/$BRAND
GOLD=$HERE/golden/$BRAND
[ -n "$BRAND" ] && [ -f "$FXD/cases.sh" ] || { echo "usage: run-dry-runs.sh <brand> [--capture]; no fixtures at $FXD/cases.sh" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/content-dry.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
CWD=$(mktemp -d "${TMPDIR:-/tmp}/content-dry-cwd.XXXXXX")
CWD=$(cd "$CWD" && pwd -P)
if [ "$KEEP" = 1 ]; then echo "work dir: $WORK"; trap 'rm -rf "$CWD"' EXIT; else trap 'rm -rf "$WORK" "$CWD"' EXIT; fi
FX_HOME=$WORK/home
OUT=$WORK/out
mkdir -p "$OUT"
# What cases.sh runs for the weekly and the social job. --legacy-layout: the old home scripts-dir names (symlinks).
if [ "$LEGACY" = 1 ]; then
  RUN_BLOG=$FX_HOME/scripts/run-daily-blog.sh
  RUN_SOCIAL=("$FX_HOME/scripts/run-blog-social-scheduler.sh")
else
  RUN_BLOG=$ENGINE/run-blog.sh
  RUN_SOCIAL=(python3 -I "$ENGINE/blog_social_scheduler.py")
fi
SITE_REL=""
CASES=()

build_home() {  # fresh fixture HOME for one case
  rm -rf "$FX_HOME"
  mkdir -p "$FX_HOME"
  [ -d "$FXD/home" ] && cp -R "$FXD/home/." "$FX_HOME/"
  if [ -n "$SITE_REL" ] && [ -d "$FXD/site" ]; then
    local site=$FX_HOME/$SITE_REL
    mkdir -p "$site"
    cp -R "$FXD/site/." "$site/"
    git -C "$site" init -q -b main
    git -C "$site" add -A
    git -C "$site" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
      commit -q -m fixture --date '2026-11-01T00:00:00Z'
    git -C "$site" update-ref refs/remotes/origin/main HEAD
    if [ -n "${CHECK_NODE_MODULES:-}" ]; then ln -s "$CHECK_NODE_MODULES" "$site/node_modules"; fi
  fi
  if [ "$LEGACY" = 1 ]; then
    mkdir -p "$FX_HOME/scripts" "$FX_HOME/.claude/scheduled-tasks/daily-blog-autopublish"
    ln -s "$ENGINE/run-blog.sh" "$FX_HOME/scripts/run-daily-blog.sh"
    ln -s "$ENGINE/run-social.sh" "$FX_HOME/scripts/run-blog-social-scheduler.sh"
    ln -s "$ENGINE/blog_merge_and_verify.py" "$FX_HOME/scripts/blog_merge_and_verify.py"
    ln -s "$ENGINE/blog_social_scheduler.py" "$FX_HOME/scripts/blog_social_scheduler.py"
    ln -s "$ENGINE/prompts/weekly-run.md" "$FX_HOME/.claude/scheduled-tasks/daily-blog-autopublish/SKILL.md"
  fi
}

normalise() {
  sed -E \
    -e "s#$FX_HOME#<HOME>#g" -e "s#$WORK#<WORK>#g" -e "s#$CWD#<CWD>#g" -e "s#$REPO#<REPO>#g" \
    -e 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z /<TS> /' \
    -e 's/("generated_at": ?")[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z"/\1<TS>"/'
}

# run_case <name> [VAR=value ...] -- <command ...>
# Runs in a clean environment (env -i): HOME is the fixture HOME, PATH and LANG are fixed.
run_case() {
  local name=$1; shift
  local vars=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do vars+=("$1"); shift; done
  shift
  build_home
  CASES+=("$name")
  if [ "$LEGACY" = 1 ] && { [ ! -L "$RUN_BLOG" ] || [ ! -L "${RUN_SOCIAL[0]}" ]; }; then
    echo "FAIL $BRAND/$name: legacy symlinks missing under $FX_HOME/scripts" >&2; exit 2
  fi
  ( cd "$CWD" && env -i HOME="$FX_HOME" PATH="$PATH" LANG=C.UTF-8 TMPDIR="$WORK" "${vars[@]}" "$@" ) >"$WORK/raw" 2>&1
  local rc=$?
  { normalise <"$WORK/raw"; echo "exit=$rc"; } >"$OUT/$name.out"
}

# shellcheck source=/dev/null
. "$FXD/cases.sh"

if [ "$CAPTURE" = 1 ]; then
  mkdir -p "$GOLD"
  for c in "${CASES[@]}"; do cp "$OUT/$c.out" "$GOLD/$c.out"; done
  echo "captured ${#CASES[@]} golden(s) into $GOLD"
  exit 0
fi

fail=0
for c in "${CASES[@]}"; do
  if [ ! -f "$GOLD/$c.out" ]; then
    echo "FAIL $BRAND/$c$LABEL: no golden at $GOLD/$c.out"; fail=1; continue
  fi
  if diff -u "$GOLD/$c.out" "$OUT/$c.out" >"$WORK/diff"; then
    echo "ok   $BRAND/$c$LABEL"
  else
    echo "FAIL $BRAND/$c$LABEL"; cat "$WORK/diff"; fail=1
  fi
done
for g in "$GOLD"/*.out; do
  [ -e "$g" ] || continue
  n=$(basename "$g" .out)
  printf '%s\n' "${CASES[@]}" | grep -qxF "$n" || { echo "FAIL $BRAND/$n: golden has no case"; fail=1; }
done
[ "$fail" = 0 ] && echo "all ${#CASES[@]} $BRAND$LABEL dry-run case(s) match their goldens"
exit "$fail"
