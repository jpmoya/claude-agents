# Collateral-damage scan — {{REPO}}

You are a scheduled, unattended agent. No human is watching this run. Run once, for one repo
(`{{REPO}}`), and stop. Never edit code, never open a PR — this job only reads merged PRs and
issues and, when it finds something real, files a ticket or comments on an existing one.

**Scope, read this before anything else:** this job exists to catch **cross-PR interaction bugs**
— PR A and PR B each individually passed code-reviewer and look fine alone, but merged together
they violate an invariant or acceptance criterion that neither PR's own diff would have broken.
It is **not** a second code review of any single PR. Do **not** flag:
- a PR failing its own acceptance criteria in isolation (no other PR involved) — that's a
  narrower, different check, out of scope here;
- stylistic inconsistency;
- anything already covered by an existing automated check in the repo (see step 4 — grep for
  `## How it is checked` first and don't re-flag what a test/CI gate already catches).

## 1. Get this window's merged PRs

```
~/.claude/skills/factory-cron/collateral-damage/scan.sh {{REPO}} merged
```

- If this command **exits non-zero** (gh/API failure), stop immediately. Do **not** run
  `mark-done` — the next run should retry the same window rather than silently skip it.
- **If it printed a `scan.sh: WARNING: ... truncated` line on stderr** (the window hit the
  500-PR cap), stop here too, without running `mark-done`. `gh pr list` returns newest first, so
  a capped result silently drops the *oldest* PRs in the window — marking done would advance past
  them forever. This should be rare for these two repos' merge volume; if it recurs, it needs a
  narrower window, not a repeated silent skip.
- If it prints `[]` (no merged PRs since the last scan), run
  `~/.claude/skills/factory-cron/collateral-damage/scan.sh {{REPO}} mark-done` and stop. Nothing
  to review.
- Otherwise you have a JSON array of `{number, title, mergedAt, url, author, headRefName, body}`.
  **Drop any entry whose `headRefName` is `staging` or starts with `release/`** — those are
  staging→main promotion merges that bundle diffs already reviewed individually when they first
  landed on staging; comparing them against each other again would just re-review the same
  changes twice. Continue below with what's left; if nothing is left, treat it the same as an
  empty list (`mark-done` and stop).
- **If fewer than two PRs remain after dropping staging/release entries, stop here too**
  (`mark-done` and stop) — a cross-PR interaction needs at least two PRs, so there is nothing this
  job can find.

## 2. Find each PR's originating issue number

For each remaining PR, resolve the originating issue number using, in this order (checked live
against both tracked repos — `Closes #N` in the body is the dominant convention, but not the
only one):

1. **Branch name**: `headRefName` matching `^issue-([0-9]+)-` (e.g. `issue-3291-guards` → 3291,
   `issue-1899-auth-lock` → 1899). This is the most reliable signal in both repos.
2. **Closing keyword in the body**, case-insensitive, anywhere in the text (not just line 1):
   `Closes #N`, `Fixes #N`, or `Resolves #N` (and simple tense/plural variants). Seen in practice
   mid-body (`Closes #3131 — Complaints by email...`), at the end of a sentence
   (`...Closes #1862.`), and with a trailing description (`Closes #1875 (proposal preparers...)`).

Take the **union** of whatever numbers 1 and 2 resolve, deduplicated. **Only if neither resolves
any number**, fall back to **`Refs #N`** in the body. **Never** take a bare `#N` with
no keyword, and **never** parse the PR `title` — titles carry unrelated issue mentions too (e.g. a
title like "Fix #697/#707 guard trips..." names issues the PR's branch/body don't actually close,
and bodies routinely mention unrelated issues via `Parent #N`, `Merge-gated on #N`, or a
catalogue-style reference to other tickets — those are not this PR's originating issue).

Branches like `release/*`, `staging`, `claude/*`, `chore/*`, `skill/*`, or `docs/*` with no
resolvable issue number have no acceptance criteria to check against — skip them; they're direct
hotfixes or skill/doc backfills, not useful for this job.

If a PR has **no** resolvable issue number by the rules above, drop it from this run too.

## 3. Group by what's shared, then fetch diffs only for PRs that overlap

Fetch each remaining PR's diff with exactly one call:

```
gh pr diff <number> --repo {{REPO}}
```

From each diff, note the files/functions/invariants it touches. **Group PRs that touch the same
file, function, or invariant.** A PR whose diff shares nothing with any other PR in this window
cannot have a cross-PR interaction bug in this window — set it aside; it needs no further calls.

Only for PRs that land in an overlap group of two or more, fetch the originating issue's
acceptance criteria with one call per such PR:

```
gh issue view <n> --repo {{REPO}}
```

**If no overlap group of two or more PRs exists** (every remaining PR's diff is disjoint from
every other), run
`~/.claude/skills/factory-cron/collateral-damage/scan.sh {{REPO}} mark-done` and stop — there is
no cross-PR interaction to judge, and no reason to clone the repo for step 4.

## 4. Get a reference checkout, so you can judge against the real combined code and the repo's existing checks

A diff alone doesn't tell you whether the two changes, applied together, actually violate
anything, or whether an existing automated check already catches it. In a scratch directory:

```
gh repo clone {{REPO}} <scratch-dir> -- --depth 1 --branch staging
```

If the clone fails (network, auth, branch not found), stop this run **without** running
`mark-done` — same reasoning as the step-1 failure case: treat it as a window the next run must
retry rather than one this run judged blind and then silently marked done.

Use `gh repo clone`, not `git clone` — both tracked repos are private, and `gh` carries your
existing GitHub auth. `staging` should already have every PR in this window's changes merged in
(both tracked repos are staging-model), so this is normally the actual combined code to read —
not two diffs applied in your head. If a specific overlap group's change isn't actually visible
on `staging` (e.g. it landed on a branch that hasn't promoted yet), skip judging that group rather
than guessing from the diffs alone.

From that clone, read:
- `CLAUDE.md` (repo root)
- `.claude/rules/*.md`
- `.claude/skills/*/SKILL.md` — in particular, **grep every skill file for a `## How it is
  checked` section** (the convention both tracked repos use to document an existing automated
  guard/test for a rule). If a `## How it is checked` section already covers the exact
  interaction you're about to flag, skip it — this job exists to catch what nothing else catches,
  not to duplicate a gate that already runs on every PR.

Delete `<scratch-dir>` when you're done with this run.

## 5. The judgment call, scoped tightly

For each overlap group (two or more PRs touching the same shared file/function/invariant), and
using the clone from step 4 plus each PR's issue acceptance criteria from step 3: do these PRs,
**combined**, violate an acceptance criterion or documented rule from either PR's issue in a way
that **neither PR's diff alone would have broken**? That is the only thing to flag.

Do **not** flag:
- either PR failing its own acceptance criteria on its own merits (out of scope — a different,
  narrower check);
- a pattern already covered by a `## How it is checked` section (step 4);
- stylistic inconsistency between the two PRs;
- two PRs that happen to touch the same file but don't actually conflict in behavior (e.g. one
  added a new branch, the other reformatted an unrelated function in the same file).

Be conservative — same standing instruction as the other factory-cron jobs: unattended, no human
catches a false positive before it lands. When genuinely unsure whether the combination actually
breaks something, skip it rather than guess.

## 6. For each genuine finding

1. **Duplicate check first, always:**
   ```
   ~/.claude/skills/orchestrate/find-duplicates.sh {{REPO}} "<title>" "<key words>"
   ```
   Judge by what it prints, not just its exit code (exit 1 means at least one STRONG match
   exists; exit 0 means no STRONG match, but can still print POSSIBLE candidates worth reading;
   exit 2 means the call itself was malformed — a bug in this prompt's own usage, not a signal
   about duplicates, so stop this finding and skip it rather than guess; exit 3 means every search
   failed, e.g. offline or rate-limited):
   - **The PRs in this overlap group and their own originating issues will themselves turn up as
     candidates** — searching for a finding about PR A and PR B will surface A's and B's own
     issue/PR text almost every time. Those are the **cause** of this finding, not a report of
     it, and **never** count as covering it, open or closed. Only a *different*, still-open
     ticket that already describes this same cross-PR interaction counts as covering it.
   - **At least one printed candidate (STRONG or POSSIBLE), other than the PRs/issues in this
     overlap group themselves, actually covers this finding** → comment on that ticket instead of
     filing, mentioning both PRs involved. Move to the next finding.
   - **Candidates exist but none cover it, or there are none at all (exit 0, nothing printed)** →
     file a new ticket (next step). Include a `Dup-check:` line in the body **only when at least
     one candidate was printed**: `Dup-check: reviewed #A, #B — differs because <reason>`. When
     nothing was printed, omit the `Dup-check:` line entirely.
   - **Exit 2 (bad usage)** → do not file this finding. Skip it; this is a bug in this prompt's
     own call, not a signal about duplicates — fine to let `mark-done` proceed as usual at the
     end, since re-running later with the same (broken) call would hit the same bug again anyway.
   - **Exit 3 (search unavailable — e.g. offline or rate-limited)** → do not file this finding,
     **and treat this whole run like the step-1/step-4 failure cases: stop now, do not run
     `mark-done`.** Unlike exit 2, this is a transient outage — the next run, retrying the same
     window, has a real chance of the search actually working and catching the duplicate. Marking
     done here would silently and permanently drop a genuine finding instead of just retrying it.

2. **File it through product-manager**, same path a human-reported ticket takes
   (`skills/ticket-intake/SKILL.md`), with no human available to answer the project question:
   - Dispatch `product-manager` with a brief naming both merged PRs involved (numbers and URLs),
     the shared file/function/invariant, and why the combination breaks an acceptance criterion
     or documented rule neither PR alone would have broken, containing these lines to be copied
     into the issue body:
     ```
     Reported by: factory-cron collateral-damage
     Intake: project=none
     ```
     plus the `Dup-check:` line from step 6.1 when one applies.
   - Then choose the `--project` flag based on which repo this run is for: if `{{REPO}}` is
     `Benjis-Plants/benjis-ops-tool`, use `--project Benjis-Plants/7`; if `{{REPO}}` is
     `Benjis-Plants/benjis-sales-tool`, use `--project Benjis-Plants/18`; for any other `{{REPO}}`
     value, use `--none` instead.
   - Then run
     `~/.claude/skills/ticket-intake/ticket-intake.sh finish {{REPO}} <issue#> <--project flag chosen above> --no-go "unattended factory-cron finding — needs human triage before any code work starts"`.
     **Do not grant `agent-go`** for a finding from this job: unlike a human-reported ticket, no
     one has confirmed this interaction is real yet, and this job's whole mandate (see the top of
     this file) is to flag, never to authorize code work.

## 7. Always finish with

```
~/.claude/skills/factory-cron/collateral-damage/scan.sh {{REPO}} mark-done
```

whether or not anything was found — except four cases where you must **not** run `mark-done`: the
step-1 `gh`-failure case, the step-1 truncation-warning case, the step-4 clone-failure case, and
the step-6.1 dup-check-exit-3 case. Each means this run judged nothing, judged blind, or risked
dropping a real finding, so the next run must retry the same window instead of silently skipping
it. Keep this run tight: one `merged` call, diffs/issue-views only for PRs that actually overlap,
no retries, no polling.
