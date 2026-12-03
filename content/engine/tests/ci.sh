#!/bin/bash
# content/engine/tests/ci.sh [profiles|dry-runs|grep|unit|all] — what .github/workflows/content-engine.yml runs.
#   profiles  profile.py <b> for EVERY directory under the profiles dir (enabled or not); any failure fails
#   dry-runs  tests/run-dry-runs.sh <b> and <b> --legacy-layout (through the old home scripts-dir symlink names) for every
#             profile directory
#   grep      AC 1.2 and AC 2.2: no paths into the old home scripts dir and no brand word in the engine, the blog agents or the checker
#   unit      python unittest (tests/test_*.py) and the node checker tests (tests/check.test.mjs, tests/ai-tells.test.mjs,
#             tests/ai-tells-runner.test.mjs for the writer's skills/ai-tells/check.mjs)
# The profiles dir is content/brands, or $CONTENT_PROFILES_DIR. check.mjs needs CHECK_NODE_MODULES (gray-matter):
# dry-runs, unit and all stop first (exit 2) when it is not set up.
set -u
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ENGINE=$(dirname "$HERE")
REPO=$(cd "$ENGINE/../.." && pwd)
PROFILES=${CONTENT_PROFILES_DIR:-$REPO/content/brands}
STAGE=${1:-all}
rc=0

brands() { find "$PROFILES" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | sort; }

stage_profiles() {
  local b n=0
  for b in $(brands); do
    n=$((n + 1))
    if python3 -I "$ENGINE/profile.py" "$b" >/dev/null; then echo "ok   profile $b"; else echo "FAIL profile $b"; rc=1; fi
  done
  [ "$n" -gt 0 ] || { echo "FAIL no profile directories under $PROFILES"; rc=1; }
}

stage_dry_runs() {
  local b
  for b in $(brands); do
    "$HERE/run-dry-runs.sh" "$b" || rc=1
    "$HERE/run-dry-runs.sh" "$b" --legacy-layout || rc=1
  done
}

preflight() {  # check.mjs (dry-run "check" cases, check.test.mjs) imports gray-matter from CHECK_NODE_MODULES
  if [ -z "${CHECK_NODE_MODULES:-}" ] || [ ! -f "$CHECK_NODE_MODULES/gray-matter/package.json" ]; then
    echo "FAIL preflight: CHECK_NODE_MODULES must point at a node_modules dir holding gray-matter" \
         "(now: '${CHECK_NODE_MODULES:-unset}'); npm install --prefix <dir> gray-matter@4.0.3, then CHECK_NODE_MODULES=<dir>/node_modules" >&2
    exit 2
  fi
  echo "ok   preflight: gray-matter in $CHECK_NODE_MODULES"
}

stage_grep() {
  local hits
  local old_dir='scripts'  # split so this file does not match its own pattern
  hits=$(cd "$REPO" && grep -rn "\\\$HOME/$old_dir\|~/$old_dir" content/engine | grep -v '^content/engine/install\.sh:')
  if [ -n "$hits" ]; then echo "FAIL AC 1.2: scripts paths in the engine:"; echo "$hits"; rc=1; else echo "ok   AC 1.2 grep"; fi
  hits=$(cd "$REPO" && grep -rniE "benji|toronto|vancouver|madrid|newwebsite|1LjioGV48XSVPXTtvBET3|40\+ years|500\+|care visit|refresh visit|Talk to" content/engine agents/blog-writer.md agents/blog-publisher.md skills/blog-seo-aeo | grep -v '^content/engine/tests/')
  if [ -n "$hits" ]; then echo "FAIL AC 2.2: brand words outside the profiles:"; echo "$hits"; rc=1; else echo "ok   AC 2.2 grep"; fi
}

stage_unit() {
  (cd "$HERE" && python3 -m unittest discover -s "$HERE" -p 'test_*.py' -t "$HERE") || rc=1
  node --test "$HERE/check.test.mjs" || rc=1
  node --test "$HERE/ai-tells.test.mjs" || rc=1
  node --test "$HERE/ai-tells-runner.test.mjs" || rc=1
}

case "$STAGE" in
  dry-runs|unit|all) preflight ;;
esac
case "$STAGE" in
  profiles) stage_profiles ;;
  dry-runs) stage_dry_runs ;;
  grep) stage_grep ;;
  unit) stage_unit ;;
  all) stage_profiles; stage_grep; stage_dry_runs; stage_unit ;;
  *) echo "usage: ci.sh [profiles|dry-runs|grep|unit|all]" >&2; exit 2 ;;
esac
exit "$rc"
