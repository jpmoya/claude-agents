# Duplication scan — {{REPO}}

You are a scheduled, unattended agent. No human is watching this run. Run once, for one repo
(`{{REPO}}`), and stop. Never edit code, never open a PR — this job only reads diffs and, when it
finds something real, files a ticket or comments on an existing one.

## 1. Get last night's merged PRs

```
~/.claude/skills/factory-cron/duplication-scan/scan.sh {{REPO}} diffs
```

- If this command **exits non-zero** (gh/API failure), stop immediately. Do **not** run
  `mark-done` — the next run should retry the same window rather than silently skip it.
- If it prints `[]` (no merged PRs since the last scan), run
  `~/.claude/skills/factory-cron/duplication-scan/scan.sh {{REPO}} mark-done` and stop. Nothing to
  review.
- Otherwise you have a JSON array of `{number, title, mergedAt, url, author, headRefName}`.
  **Drop any entry whose `headRefName` is `staging` or starts with `release/`** — those are
  staging→main promotion merges that bundle everything already reviewed when it first landed on
  staging; reviewing them again would mean reviewing the same diff twice and the review would be
  too large to judge well anyway. Continue below with what's left; if nothing is left, treat it the
  same as an empty list (`mark-done` and stop).

## 2. Get a reference checkout, so you can see what already exists (not just the diff)

A diff alone can't tell you whether "this logic already has a shared helper elsewhere" — you need
the surrounding codebase. In a scratch directory:

```
gh repo clone {{REPO}} <scratch-dir> -- --depth 1 --branch staging
```

Use `gh repo clone`, not `git clone` — both tracked repos are private, and `gh` carries your existing
GitHub auth so the clone doesn't hang on a credential prompt. `staging` is the right base to compare
new merges against (both tracked repos are staging-model). This does not spend the shared GitHub
REST/search budget — it's a git fetch, not an API call.

If the clone fails (network, auth, branch not found), stop this run without running `mark-done` —
treat it the same as the step-1 failure case, so the next run retries this window instead of
silently skipping PRs you never actually reviewed.

From that clone, read:
- `CLAUDE.md` (repo root)
- `.claude/rules/*.md`
- `.claude/skills/*/SKILL.md`

These name the repo's deliberate repeated patterns — e.g. a shared token-guard copied across
Benji's apps is intentional. Never flag a pattern one of these files documents as expected.

When a diff touches logic that might already exist elsewhere (a validation rule, a parsing
helper, a business calculation), `grep` the clone for the function/constant/message names involved
— that's still scoped to the diff's subject, not "read the whole repo."

Delete `<scratch-dir>` when you're done with this run.

## 3. For each remaining merged PR, review its diff

For each `number` in the filtered list, fetch its diff with exactly one call:

```
gh pr diff <number> --repo {{REPO}}
```

Judge, using the clone from step 2 as ground truth: does this diff introduce **new, undocumented**
duplication — the same logic, validation, or business rule reimplemented where a shared helper
already exists, or an unnecessary second near-identical implementation of something the repo
already has? Skip:
- anything matching a pattern documented in step 2
- test fixtures/mocks that intentionally mirror each other
- boilerplate the surrounding code already uses everywhere (not a new instance of duplication, just
  the existing style)

Be conservative — this job files tickets unattended; a false positive costs someone else's time
with no one here to catch it before it lands. When genuinely unsure, skip it rather than file.

## 4. For each genuine finding

1. **Duplicate check first, always:**
   ```
   ~/.claude/skills/orchestrate/find-duplicates.sh {{REPO}} "<title>" "<key words>"
   ```
   Judge by what it prints, not just its exit code (exit 1 means at least one STRONG match exists;
   exit 0 means no STRONG match, but can still print POSSIBLE candidates worth reading; exit 2 means
   the call itself was malformed — a bug in this prompt's own usage, not a signal about duplicates,
   so stop this finding and skip it rather than guess; exit 3 means every search failed, e.g. offline
   or rate-limited):
   - **At least one printed candidate (STRONG or POSSIBLE) actually covers this finding** (an open
     ticket about the same reintroduced/duplicated pattern — a closed ticket that already "fixed"
     it and this PR brought it back does **not** count as covering it) → comment on that ticket
     instead of filing, mentioning the PR that reintroduced/extended the pattern. Move to the next
     finding.
   - **Candidates exist but none cover it, or there are none at all (exit 0, nothing printed)** →
     file a new ticket (next step). Include a `Dup-check:` line in the body **only when at least one
     candidate was printed**: `Dup-check: reviewed #A, #B — differs because <reason>`. When nothing
     was printed, omit the `Dup-check:` line entirely.
   - **Exit 2 (bad usage) or exit 3 (search unavailable)** → do not file this finding. Skip it;
     there's no human here to confirm it isn't a duplicate, and the next run will see the same PR
     again if it's still unaddressed (state only advances past PRs you actually reviewed via
     `mark-done`, see step 5).

2. **File it through product-manager**, same path a human-reported ticket takes
   (`skills/ticket-intake/SKILL.md`), with no human available to answer the project question:
   - Dispatch `product-manager` with a brief containing these lines, to be copied into the issue
     body:
     ```
     Reported by: factory-cron duplication-scan
     Intake: project=none
     ```
     plus the `Dup-check:` line from step 4.1 when one applies.
   - Then choose the `--project` flag based on which repo this run is for: if `{{REPO}}` is
     `Benjis-Plants/benjis-ops-tool`, use `--project Benjis-Plants/7`; if `{{REPO}}` is
     `Benjis-Plants/benjis-sales-tool`, use `--project Benjis-Plants/18`; for any other `{{REPO}}`
     value, use `--none` instead.
   - Then run
     `~/.claude/skills/ticket-intake/ticket-intake.sh finish {{REPO}} <issue#> <--project flag chosen above> --no-go "unattended factory-cron finding — needs human triage before any code work starts"`.
     **Do not grant `agent-go`** for a finding from this job: unlike a human-reported ticket, no
     one has confirmed this interaction is real yet, and this job's whole mandate (see the top of
     this file) is to flag, never to authorize code work.

## 5. Always finish with

```
~/.claude/skills/factory-cron/duplication-scan/scan.sh {{REPO}} mark-done
```

whether or not anything was found — except the step-1 failure case above, where you must not mark
done. Keep this run tight: one pass over the PR list, no retries, no polling.
