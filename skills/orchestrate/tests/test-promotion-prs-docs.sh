#!/bin/bash
# Issue #164 — sessions open staging->main promotion PRs directly; no pipeline ticket; fixes land on staging first.
# #442: wrapped in a run_test function — the bare `exit $fail` at file level killed run-tests.sh (sourced) before the 47 files after this one ran
HERE_PP=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

test_pp_promotion_prs_docs() {
  local ROOT C S PM L fail
  ROOT=$(cd "$HERE_PP/../../.." && pwd)
  C="$ROOT/CLAUDE.md"; S="$ROOT/skills/release-promotion/SKILL.md"; PM="$ROOT/agents/delivery-lead.md"   # #192: content moved from project-manager.md (now a thin alias)
  fail=0
  chk() { if ! grep -qE "$2" "$3"; then echo "FAIL: $1"; fail=1; fi; }
  chk "release-promotion skill: session opens promotion PR itself from a worktree" 'opens the (promotion )?PR itself from a worktree' "$S"
  chk "release-promotion skill: only ancestors of origin/staging" 'ancestors? of `origin/staging`' "$S"
  chk "release-promotion skill: read-only prod-migration ledger check in PR body" 'prod-migration ledger check' "$S"
  chk "release-promotion skill: no pipeline ticket for a promotion" 'No pipeline ticket' "$S"
  chk "release-promotion skill: fixes land on staging first, never only on release branch" 'never committed only to the release branch' "$S"
  # staging.{1,4}main tolerates the arrow being a multi-byte UTF-8 char: under LC_CTYPE=C, grep's `.` matches one byte, not one codepoint
  chk "CLAUDE.md: line 11 carves out promotions" 'except (for )?(a |the )?(staging.{1,4}main )?promotion' "$C"
  chk "project-manager.md: preparing a promotion PR is done directly, merging JP-only" 'preparing a promotion PR.*directly|directly.*preparing a promotion PR' "$PM"
  # #221 — PR body states the ledger check as found; never pre-claims a prod apply
  L=$(grep -F 'Exception — promotion PRs' "$S")   # moved from CLAUDE.md to the release-promotion skill
  echo "$L" | grep -qE 'as found at writing time' && echo "$L" | grep -qE 'pending — apply and record before merge' || { echo "FAIL: release-promotion skill: ledger check stated as found, pending files marked 'pending — apply and record before merge'"; fail=1; }
  echo "$L" | grep -qE 'never states? (that )?a migration (was )?applied' && echo "$L" | grep -qE 'until its production ledger row exists' && echo "$L" | grep -qE 'applied_at' || { echo "FAIL: release-promotion skill: no applied/recorded claim until prod ledger row exists; apply reported in a comment quoting applied_at"; fail=1; }
  # negative-safe: "applied to production" only inside a never/until clause
  if echo "$L" | grep -qiE 'applied to production' && ! echo "$L" | grep -qiE '(never|until)[^.]*applied to production|applied to production[^.]*until'; then echo "FAIL: release-promotion skill: 'applied to production' outside a never/until clause"; fail=1; fi
  # #222 — kill-switched auto-release workflow named in the promotion exception
  echo "$L" | grep -qF 'release/auto-' || { echo "FAIL: release-promotion skill: promotion exception names release/auto-* PRs"; fail=1; }
  [ $fail -eq 0 ] && echo "PASS"; return $fail
}

run_test test_pp_promotion_prs_docs
