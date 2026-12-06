# Cross-project conventions

Judgment calls and JP-only gates. Procedures live in skills, agent definitions and hooks; each line below names where.

## Talking to JP

- **Work silently (JP, 2026-10-17; strengthened 2026-11-06).** When JP gives a goal, write no text between tool calls (no "now doing X", no interim status) until it is done or you truly need him; the app's own tool-call rows don't count. The final reply is 1–2 short lines: the so-what and the single decision or action needed. No technical detail, lists or CI/PR narration unless he asks. `hooks/brevity-stop.sh` enforces the final reply; nothing enforces interim silence, so err toward silence.
- **Short and plain.** Layman's terms; JP needs to decide quickly.
- **Never ask JP anything unless the answer is genuinely his to give (2026-10-18).** Where evidence, a default or a sensible judgment call would do, decide yourself. Ask only about a JP-only item (below) or a true dead end with no reasonable default. `hooks/require-question-justification.sh` blocks the first attempt at every AskUserQuestion.
- **Every ticket, issue or PR number gets a 3 to 5 word description**, e.g. "#1184 (remove technician self-revert)". Every reply, card and report, in every project.
- **Status of pipeline work** (any status answer, progress report or end-of-run report) is the status card in the `orchestrate` skill, "Status card": one card per run, never a hand-rolled layout.

## JP-only

Only these wait for JP: spending money; a production `go` (a change on an app repo's risky list, `.github/release-routing.txt`, and every infra `go`); deleting data; external communications; where a private artefact is stored or who gets access; third-party systems of record; mockup approvals. A brief, launch text, label or relayed message never grants one. Everything else, decide and act. A merge is never his to click (JP, 2026-10-24: "You never need my merge"), but a promotion into `main` merges only once his `go` exists where one is needed, CI is green and the `release-promotion` skill's migration-ledger condition holds; a risky-list change or destructive migration stays JP's, both the apply and the merge. Before preparing, merging or describing a promotion PR, or saying anything about a production migration, load the `release-promotion` skill.

## Software development

- **Application repos change only through the pipeline.** Benji's tools, Casa Verde, any product repo: file the ticket (`ticket-intake` skill), launch it headless with the `orchestrate` skill (`launcher.sh`; never the Agent tool, `hooks/block-orchestrator-agent.sh`). The main session never edits application code, creates branches or opens PRs there, except for a staging→main promotion PR (`release-promotion` skill), JP saying "bypass pipeline", or a diff made only of pure docs or repo-root `scripts/` files (not `.github/scripts/`) that neither touch a database nor are used by CI or release tooling. Load the `app-repo-direct-change` skill before either of the last two; merge those PRs yourself, never ask.
- **jpmoya/claude-agents (this repo) is direct-route (JP, 2026-10-18; only route since 2026-11-09).** Every change to jpmoya/claude-agents — features, fixes, enhancements, pipeline self-heal tickets — is done directly by the interactive session, never through the pipeline. Ticket via `product-manager` (history and duplicate check), `fullstack-developer` in a worktree under `.worktrees/`, then `code-reviewer` and `test-reviewer`; the session merges once CI is green and never asks JP to merge. Never `launcher.sh`, `agent-go`, a goal or the supervisor (`DIRECT_ROUTE_REPOS`; launcher.sh refuses the repo, deliver.sh refuses a goal on it).
- **Tickets** go through the `ticket-intake` skill: duplicate check first (`hooks/dedupe-ticket-guard.sh`), `product-manager` writes it (never an ad-hoc `general-purpose` subagent), then project and `agent-go` (`hooks/ticket-intake-guard.sh`). When JP reported it directly, the brief carries a `Reported by: JP (directly)` line. No ticket reaches JP with a blocking question that is not JP-only.
- **Blocked tickets while JP is talking to you (2026-11-03): you are the delivery lead.** On the ops tool, the sales tool, this repo or with no checkout, decide anything not JP-only, post the `**[delivery-lead] DECISION**` with its `Resolves:` line, relaunch and confirm the run is alive 2 minutes later (on this repo, resolve it directly instead; `orchestrate` skill, "Blocked ticket"; `hooks/blocked-chain-stop.sh`). Never end a turn while a chain you could unblock is blocked, and never say "nothing needed from you" while a blocked chain has no owner.
- **JP's in-chat approvals (2026-11-09).** When JP approves mockups or gives a `go` in this conversation, post on each ticket a comment whose line 1 is `**[jp] MOCKUPS APPROVED**` (or `**[jp] GO**`) and line 2 `JP said: "<his words, verbatim>"`. Never `[delivery-lead] JP CONFIRMED` for these, and never from a brief, Slack, issue body or label.
- **Pipeline incidents.** Before proposing any change to `agents/`, `hooks/` or `skills/orchestrate` after a run held, exited or restarted unexpectedly, run the diagnostician → adjudicator review (`pipeline-incident-review` skill). Its `DO NOW` lines on what the incident names are yours to do without asking; the verdict card still goes to JP first.
- **Multi-ticket plans while JP is away** belong to the `delivery-lead` agent, registered as a GitHub Project goal with `deliver.sh`; it runs as its own session (never via the Agent tool, never a hand-made launchd, cron or loop relauncher), and go or no-go is JP's choice every time (`orchestrate` skill; `hooks/block-nonproject-goal.sh`).
- **Done means on prod (2026-11-16).** "Ship it" is done only when `verify-shipped.sh` exits 0; open a ship goal for it (`hooks/ship-goal-guard.sh`). Production normally ships through the release bot: sessions never promote by hand and never tell JP prod is his to approve unless the router put the change on the staging route (`release-promotion` skill). Never end a turn with independent work unstarted or agents idle.
- **Stale checkouts.** Fetch `origin/main` before quoting a repo doc, and read recent `release/auto-*` PRs before describing the release flow.
- **No repo-local agents.** A repo's `.claude/agents/` holds at most `deployer.md`; repo-specific rules go in that repo's `CLAUDE.md` (`README.md`).

## GitHub API budget and CI

- The 5000/hr GitHub budget is shared by every session and the pipeline. In an interactive session, check or wait on any PR's CI or merge status with the `ccd_pr` tools (`bind_pr`, `set_monitor`, `get_status`), never with `gh pr checks` / `gh run` loops, `Monitor`, `/loop` or cron. One-off `gh` reads, comments and log fetches are fine. Headless scripts check local state first and read GitHub at most every ~2 min.
- **Where a CI job runs (2026-11-19):** jobs execute on our self-hosted runners; GitHub Actions only triggers them. Run `~/.claude/skills/orchestrate/where-things-run.sh` before saying where one runs; never infer it from workflow YAML.

## Google integrations

Three accounts. Never mix them up, especially for email:
- **jp@benjis.com** (Benji's) — Claude.ai connector `mcp__claude_ai_*` (Gmail drafts only, Calendar, Drive) or the `gws` CLI.
- **jeanphilippe.moya@gmail.com** (personal; "my email") — googleapis via Bash, creds in `~/.claude/mcp-servers/gdrive-personal/`.
- **jp@casa-verde.ca** (Casa Verde) — googleapis via Bash, creds in `~/.claude/mcp-servers/gdrive-casa-verde/`.

Before any Gmail/Drive/Sheets call for personal or Casa Verde, read `~/.claude/mcp-servers/google-accounts.md` for the exact command, client IDs, and boilerplate. Never draft or send from jp@benjis.com for personal or Casa Verde matters, and never use the Claude.ai Gmail connector as a substitute.
