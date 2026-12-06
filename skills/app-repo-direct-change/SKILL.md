---
name: app-repo-direct-change
description: Use before editing a file, creating a branch or opening a PR directly in an application repo (Benji's ops tool, sales tool, Casa Verde, any product repo) instead of launching the pipeline. Covers the only two cases where that is allowed - JP saying "bypass pipeline" (JP-directed hotfix) and a diff confined to repo-root scripts/ or pure docs (trivial-change path) - plus who merges, which tests to run, and what still has to go through the pipeline. Not for jpmoya/claude-agents (always direct route) and not for promotion PRs (release-promotion skill).
---

# Direct changes in an application repo

By default every code change in an application repo (features, bug fixes, regressions, refactors) goes through the pipeline: the `ticket-intake` skill files the ticket, the `orchestrate` skill launches it. The interactive session does not edit application code, create branches or open PRs there itself. There are exactly three exceptions: the two below, and a staging→main promotion PR (the `release-promotion` skill). Nothing here unlocks the Prohibited-actions list, destructive database changes or the staging-route (risky-list) rules; those stay exactly as strict.

## 1. JP-directed hotfix (JP, 2026-11-03; merge direction 2026-11-05)

Applies only when JP says the phrase **"bypass pipeline"** together with a direct code-change request in an application repo.

1. Run the duplicate check (`~/.claude/skills/orchestrate/find-duplicates.sh <owner/repo> "<title>" "<key words>"`) and file the GitHub issue describing the fix, for history. File it through `ticket-intake` with `Intake: project=none go=no — bypass-pipeline hotfix` so the supervisor does not launch a duplicate run.
2. New branch off the repo's integration branch. Never commit straight to `staging` or `main`.
3. Edit the code, run the repo's existing tests locally, open a PR.
4. Once CI is green and the PR is mergeable (no conflicts), merge it yourself. Never ask JP whether to merge (JP, 2026-11-05: "stop fucking asking me if I want to merge", "fix it permanently so I don't get asked"). This is about not asking, not about silence: report that the merge happened.

## 2. Trivial-change path (JP, 2026-11-12)

The path decides, not your judgment of "small". Every file in the diff must be one of:

- a file under the repo-root `scripts/` directory (not `.github/scripts/`, which is release/infra tooling), **except** a script that writes to a database (migrations, seed or backfill scripts, anything invoking a DB client or running SQL) and any script referenced from that repo's `.github/workflows/**` or `package.json` (release and CI tooling the pipeline depends on, such as a version-bump or CI-classifier script);
- pure documentation: `*.md` outside `.claude/**`, or anything under `docs/**`.

If even one file falls outside these, the whole change goes through the pipeline.

When it qualifies: no ticket, no orchestrator. New branch off the repo's current integration branch (never commit straight to `staging`/`main`), run any existing local tests or lint for the changed files, open a PR, and merge it yourself once it is mergeable, without asking JP (the same standing direction as the hotfix path).
