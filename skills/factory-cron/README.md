# factory-cron

Scheduled "factory" review jobs from `software-factory-cron-addendum.md`. Not skills (skills are context an agent loads by task); these are scheduled jobs that run on their own, with no human in the loop until a digest or ticket lands.

Shared rules for every job here:
- One repo per run, never all repos in one reasoning pass.
- Scoped to a diff or a short window, never "read the whole repo."
- Findings become tickets or a posted digest, never a direct code change.
- Minimal, bounded `gh` usage per run (the shared GitHub API rate-limit rule in each repo's
  CLAUDE.md) — one listing call per repo, plus only the per-item follow-up calls a job's own spec
  requires (e.g. one diff fetch per merged PR), never polling.

Build order (per the addendum): #4 PR digest first (zero risk) → #2's mechanical half (test count/runtime) → #1 (duplication scan) and #2's judgment half, once a repo's Step-2 risk skills exist → #3 last (needs everything else in place). Both tracked repos already have `.claude/skills/*` (checked live), so #1's prerequisite is met.

## duplication-scan/ (job #1)

`scan.sh <owner/repo> {since|diffs|mark-done}` finds merged PRs since the last successful scan for
one repo (`Benjis-Plants/benjis-ops-tool`, `Benjis-Plants/benjis-sales-tool`) with exactly one
`gh pr list` call; state tracked in `duplication-scan/state/<owner>-<repo>.json`. `PROMPT.md` is the
template the scheduled cloud agent runs per repo: it drops staging/release merge PRs from that list,
clones the repo's `staging` branch once (git, not a REST call) to read `CLAUDE.md`,
`.claude/rules/*.md` and `.claude/skills/*/SKILL.md` for already-documented/intentional duplication
and to compare against, fetches each remaining PR's diff (one `gh pr diff` call per PR, done by the
agent, not by `scan.sh`), and for anything genuinely new and undocumented, runs the normal dup-check
→ `product-manager` → `ticket-intake` flow to file (or comment on an existing) ticket — never fixes
anything itself. Runs nightly via a scheduled task (`mcp__scheduled-tasks__*`, registered separately,
not part of this checkout) for each of the two tracked repos.

Known gap: `mark-done` stamps the time the agent *finishes* reviewing, not when the `diffs` query
ran. A PR that merges after the `diffs` call but before `mark-done` falls before the new
`last_scan_at` and the next run's `since` window skips it entirely. Not changed here since the
ticket pins `mark-done`'s behavior as "current time"; a tighter fix (`diffs` recording its query
time, `mark-done` reusing it) is worth doing if this starts missing PRs in practice.

To add a repo: point a new scheduled task at `PROMPT.md` with `{{REPO}}` filled in; `scan.sh` needs
no change.

## collateral-damage/ (job #3)

`scan.sh <owner/repo> {since|merged|mark-done}` finds merged PRs since the last successful scan
for one repo, same shape as job #1 but including each PR's `body` (state tracked in
`collateral-damage/state/<owner>-<repo>.json`). `PROMPT.md` drops staging/release PRs, resolves
each remaining PR's originating issue (branch name `issue-<N>-...`, or `Closes`/`Fixes`/`Resolves`
`#N` in the body), groups PRs by shared files/functions from their diffs, and flags only when two
or more PRs in the window touch the same thing in a way that, combined, violates an acceptance
criterion neither PR alone would have broken — never a single PR's own correctness, which
code-reviewer already checked at merge time.
