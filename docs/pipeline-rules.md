# Pipeline rules: background behind CLAUDE.md

`CLAUDE.md` (also JP's global `~/.claude/CLAUDE.md`, a symlink to it) holds every rule, verbatim. This page holds only non-rule background moved out of it. The rule in `CLAUDE.md` wins if the two ever disagree.

## Checking PR / CI status: why

The GitHub API rate limit (5000/hr) is a single shared budget across every interactive session, every pipeline agent, and the supervisor/orchestrator cron jobs on this account. Repeatedly polling it by hand for one PR can exhaust it for everyone — including the pipeline's own automated status checks (`supervisor.sh`, orchestrator stage transitions) — and leave the account locked out for the better part of an hour.

This is specifically about repeated/polling status checks. Raw `gh`/`gh api` calls remain the right tool for everything else — reading PR diffs or files, posting comments, filing issues, fetching workflow run logs to diagnose a specific failure, one-off lookups, etc.
