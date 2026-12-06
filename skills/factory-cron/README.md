# factory-cron

Scheduled "factory" review jobs from `software-factory-cron-addendum.md`. Not skills (skills are context an agent loads by task); these are scheduled jobs that run on their own, with no human in the loop until a digest or ticket lands.

Shared rules for every job here:
- One repo per run, never all repos in one reasoning pass.
- Scoped to a diff or a short window, never "read the whole repo."
- Findings become tickets or a posted digest, never a direct code change.
- One `gh` call per repo per run (the shared GitHub API rate-limit rule in each repo's CLAUDE.md).

Build order (per the addendum): #4 PR digest first (zero risk) → #2's mechanical half (test count/runtime) → #1 (duplication scan) and #2's judgment half, once a repo's Step-2 risk skills exist → #3 last (needs everything else in place).

## duplication-scan/ (job #1)

`scan.sh <owner/repo> {since|diffs|mark-done}` finds merged PRs since the last successful scan for
one repo (`Benjis-Plants/benjis-ops-tool`, `Benjis-Plants/benjis-sales-tool`), one `gh pr list` call
per run; state tracked in `duplication-scan/state/<owner>-<repo>.json`. `PROMPT.md` is the template
the scheduled cloud agent runs per repo: it reads each merged PR's diff (one `gh pr diff` call per
PR, fetched by the agent, not by `scan.sh`), checks it against the repo's `CLAUDE.md`,
`.claude/rules/*.md` and `.claude/skills/*/SKILL.md` for already-documented/intentional duplication,
and for anything genuinely new and undocumented, runs the normal dup-check → `product-manager` →
`ticket-intake` flow to file (or comment on an existing) ticket — never fixes anything itself. Runs
nightly via a scheduled task (`mcp__scheduled-tasks__*`, registered separately, not part of this
checkout) for each of the two tracked repos.

To add a repo: point a new scheduled task at `PROMPT.md` with `{{REPO}}` filled in; `scan.sh` needs
no change.
