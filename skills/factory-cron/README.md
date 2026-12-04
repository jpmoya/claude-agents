# factory-cron

Scheduled "factory" review jobs from `software-factory-cron-addendum.md`. Not skills (skills are context an agent loads by task); these are scheduled jobs that run on their own, with no human in the loop until a digest lands.

Shared rules for every job here:
- One repo per run, never all repos in one reasoning pass.
- Scoped to a diff or a short window, never "read the whole repo."
- Findings become tickets or a posted digest, never a direct code change.
- One `gh` call per repo per run (the shared GitHub API rate-limit rule in each repo's CLAUDE.md).

Build order (per the addendum): #4 PR digest first (zero risk) → #2's mechanical half (test count/runtime) → #1 (duplication scan) and #2's judgment half, once a repo's Step-2 risk skills exist → #3 last (needs everything else in place).

## pr-digest/ (job #4)

`pr-digest.sh <no args>` lists every open PR across the tracked repos (`Benjis-Plants/benjis-ops-tool`, `Benjis-Plants/benjis-sales-tool`, `jpmoya/claude-agents`) with CI status, review state and age, as Slack-ready text (one `gh pr list` call per repo). Posted to the shared technical Slack channel (`SLACK_TECHNICAL_CHANNEL_ID`, same channel both app repos already use for infra alerts) by the scheduled task `factory-pr-digest` (`~/.claude/scheduled-tasks/factory-pr-digest/SKILL.md`), weekday mornings. No judgment, no ticket filing — this job only reports.

To add a repo: append it to `REPOS=(...)` in `pr-digest.sh`.
