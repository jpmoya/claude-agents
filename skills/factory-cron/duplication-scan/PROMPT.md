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
- Otherwise you have a JSON array of `{number, title, mergedAt, url, author}`. Continue below.

## 2. Learn what duplication is already intentional in this repo

Before judging anything, read (bounded — don't go hunting beyond these):
- `{{REPO}}`'s `CLAUDE.md` (repo root)
- `.claude/rules/*.md`
- `.claude/skills/*/SKILL.md`

Use a local checkout of `{{REPO}}` if one exists on this host; otherwise fetch each file with
`gh api repos/{{REPO}}/contents/<path>` (base64-decode). These name the repo's deliberate repeated
patterns — e.g. a shared token-guard copied across Benji's apps is intentional. Never flag a pattern
one of these files documents as expected.

## 3. For each merged PR, review its diff

For each `number` in the list, fetch its diff with exactly one call:

```
gh pr diff <number> --repo {{REPO}}
```

Judge: does this diff introduce **new, undocumented** duplication — the same logic, validation, or
business rule reimplemented where a shared helper already exists, or an unnecessary second
near-identical implementation of something the repo already has? Skip:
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
   - Exit 1 (strong candidate) → comment on that existing ticket instead of filing (mention the PR
     that reintroduced/extended the pattern), then move to the next finding.
   - Exit 0 → no existing ticket covers it. File a new one (next step).

2. **File it through product-manager**, same path a human-reported ticket takes
   (`skills/ticket-intake/SKILL.md`), with no human available to answer the project question:
   - Dispatch `product-manager` with a brief containing these lines, to be copied into the issue
     body:
     ```
     Reported by: factory-cron duplication-scan
     Intake: project=none
     Dup-check: reviewed <none, or #A, #B — differs because <reason>>
     ```
   - Then run
     `~/.claude/skills/ticket-intake/ticket-intake.sh finish {{REPO}} <issue#> --none`
     to add `agent-go` (standalone tickets always get it — launch permission only, no JP-only gate
     is touched by this).

## 5. Always finish with

```
~/.claude/skills/factory-cron/duplication-scan/scan.sh {{REPO}} mark-done
```

whether or not anything was found — except the step-1 failure case above, where you must not mark
done. Keep this run tight: one pass over the PR list, no retries, no polling.
