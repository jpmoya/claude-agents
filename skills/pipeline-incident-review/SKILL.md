---
name: pipeline-incident-review
description: How an interactive session runs the pipeline-diagnostician → pipeline-adjudicator review and acts on the verdict. Use whenever a pipeline run held, exited, restarted or alerted unexpectedly, a status card shows a technical problem, a self-heal ticket is owed, or anyone is about to propose or file a change to the pipeline itself (agents/, hooks/, skills/orchestrate) because of an incident. Also use when a verdict card comes back and you need to know what to do with its DO NOW lines and fix ticket.
---

# Pipeline incident review (interactive session side)

The two agents carry their own method: `agents/pipeline-diagnostician.md` (read-only root cause, numbered claims with reproducing commands) and `agents/pipeline-adjudicator.md` (re-checks the claims in a fresh context, decides whether any change is needed, writes the verdict card, files the fix ticket). This skill covers only what the session around them has to do. Keeping diagnosis and ruling in separate contexts is the point: a session that already has a fix in mind bends the diagnosis toward it, and this pipeline's history is a run of compensating mechanisms stacked next to the real defect.

## When it is owed

- A run held, exited, restarted or stopped without a marker unexpectedly (one relaunch is fine; a repeat is an incident).
- A status card you are about to give says `TECHNICAL PROBLEM: Yes` and no self-heal ticket exists for it. Launch the review; do not just report that it is owed.
- Before proposing or filing any incident-driven change to `agents/`, `hooks/` or `skills/orchestrate`. A change JP directs in the conversation does not need the review.

## Running it

1. Run both from the Mac: the VM cannot reach the Mac, so a VM-side run sees only half the evidence.
2. Launch `pipeline-diagnostician` (Agent tool, or `claude --agent pipeline-diagnostician -p`). These two are ordinary on-demand agents, not pipeline stages, so the orchestrator ban does not apply. Give it the incident reference (repo#issue and/or a time window) and your first observations marked as unverified. If there is a proposal issue on jpmoya/claude-agents, give its number: the diagnostician reads only its problem section.
3. Hand the diagnostician's final report **verbatim** to `pipeline-adjudicator` in a fresh context (a new Agent call, never a continuation), plus the proposal issue number if one exists. A summary or paraphrase makes the adjudicator stop.

## Acting on the verdict

- **Give JP the verdict card** as the adjudicator wrote it. It is informational: nothing waits on him unless one of the cases below says so.
- **DO NOW lines:** carry out every `DO:` yourself, without asking JP, but only where it acts on hosts, jobs, processes or config named in the incident under review. Anything else the review noticed stays plain text on the card, never an action.
- **CHANGE? YES, net new mechanisms 0:** the adjudicator files the fix ticket itself on jpmoya/claude-agents (milestone "Pipeline fixes", label `user-feedback`, never `agent-go`). That repo is direct-route, so you implement the ticket now: worktree under `.worktrees/`, `fullstack-developer`, then `code-reviewer` and `test-reviewer`, merge when green. Never launch it through `launcher.sh` or a goal.
- **CHANGE? YES, net new mechanisms ≥ 1:** nothing is filed. A new mechanism is a design call, so put the card to JP for approval before anything is built.
- **CHANGE? NO:** nothing to build. The adjudicator recorded the verdict on the proposal or incident issue.
- **JP-only items** (spending money, a prod `go`, where a private artefact is stored / who gets access, external communications) go to JP whatever the verdict says.
- Never let the review run silently into filing: the card reaches JP first, even when the fix is already being implemented.

On the status card, list the ticket under SELF-HEAL TICKETS with a 3 to 5 word description.
