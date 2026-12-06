# Pipeline rules: detail behind CLAUDE.md

`CLAUDE.md` (also JP's global `~/.claude/CLAUDE.md`, a symlink to it) states each rule and its JP date. This page holds the longer detail, mechanics and incident causes moved out of it on 2026-12-06. The rule in `CLAUDE.md` wins if the two ever disagree.

## How the orchestrator runs

The launcher runs the orchestrator directly as the main agent of its headless process (`claude --agent orchestrator -p`), so no Agent call is involved. The orchestrator dispatches pipeline stages (test-writer, fullstack-developer, etc.) as separate `claude --agent <stage> -p` processes from Bash.

## Tickets

- Duplicate check incident (2026-10-31): ops tool #2016 (then named scheduler) duplicated #1840/#1841 and was caught only after pipeline runs had started. Since then `hooks/dedupe-ticket-guard.sh` checks every `gh issue create` / issues POST.
- When a request is part of a goal and a pre-existing ticket already covers it, add the goal label or milestone to that ticket instead of filing a new one.
- `Reported by: JP (directly)` exists because the PM's direct-report labelling rule (`agents/product-manager.md`) cannot otherwise tell, and the `user-feedback` label never gets added.

## Goals (delivery lead)

- `deliver.sh project:<owner>/<n> --go|--no-go` registers a goal. Priority is optional: `--priority <n>` only orders the queue and does not preempt a running goal. To start a goal right away, force it (`--now`) or stop the goal holding the slot.
- The project's name is `Goal: <Name>` and is the registry issue and status-page name.
- The standing `owner/repo:feedback` goals keep that spec and are slot-exempt.
- Milestone, label and `owner/repo#N` goals are refused by `hooks/block-nonproject-goal.sh`; recipe in `skills/orchestrate/SKILL.md`.
- A goal parked "held" for no progress resumes by itself when its tickets change and closes when they are done; otherwise it stays parked and shows as held on the status page.

## Interactive sessions as delivery lead: cause

The ops tech-app feedback chain sat blocked about 10h on 2026-11-02/03 because nothing could post the decision. `hooks/blocked-chain-stop.sh` now enforces the rule in the ops tool, sales tool and claude-agents checkouts and in sessions with no git checkout.

## Relaying JP's in-chat approvals: cause

benjis-ops-tool#1896: four mockup tickets were held two days because the approval was relayed in a form the gates do not accept.

## Promotion merge: migration proof

Before a session merges a promotion PR to `main` after JP's `go`:

- Find the set of migrations to check with the read-only ledger check run against the PR's merge result: every migration on `main` not recorded on production, not only the files in the PR diff.
- Prove the apply would take each file, by running its classification or reading the last deploy's migrate result. The PR's `migration-lint` job alone is narrower than the apply: a `CREATE TABLE` plus `ADD CONSTRAINT` file passes lint and is refused by the apply.
- A file the apply would refuse and that is non-destructive (permission-only, re-stated grants) is applied and recorded on production first by a session holding the production credential after JP's `go`, or its change is left out of the promotion (a `release/*` cherry-pick). A destructive or risky-list file stays JP-only, both the apply and the merge.
- A session holding the production credential records any such apply by the ledger-comment rule (PR comment written after the ledger row, quoting its `applied_at`), before the merge. No separate "click merge" ask.

## Done means on prod: mechanics

- The delivery lead obeys the rule mechanically: `goal_eval` keeps a goal open ("not live on prod") until `verify-shipped.sh` exits 0 for the merged PRs of its tickets (`agents/delivery-lead.md` section 7b).
- Cause: Faster CI v3, 2026-11-16, was reported as shipped with none of it on main.

## Checking PR / CI status: why

The GitHub API rate limit (5000/hr) is a single shared budget across every interactive session, every pipeline agent, and the supervisor/orchestrator cron jobs on this account. Repeatedly polling it by hand for one PR can exhaust it for everyone, including the pipeline's own automated status checks (`supervisor.sh`, orchestrator stage transitions), and leave the account locked out for the better part of an hour. `Monitor`, `CronCreate`, `/loop` and `ScheduleWakeup` only move the same problem, so they are no substitute for the `ccd_pr` tools.
