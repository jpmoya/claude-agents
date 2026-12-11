# status-page

Edge half of the two-host pipeline status board (issue #11, design frozen in #4 §5). A small
Cloudflare Worker: `POST /beat` (authenticated heartbeats), `GET /status.json`, `GET /` (HTML),
`GET /robots.txt`.

No `wrangler` command has been run against this directory as part of building or testing it.
Tests run entirely against the exported `fetch` handler with a hand-written mock KV
(`test/mock-kv.js`) — see `package.json` (vitest only) and `test/*.test.js`.

## What is published (issue #29)

The human-facing routes (`GET /`, `/status.json`, `/pipelines`, `/jobs`) now require Google sign-in
against an allowlist (2026-11-05, JP — see "Sign-in" below); `POST /beat`'s own bearer-token
auth is unaffected. Before sign-in was added, the page was public (no auth, `noindex` only). By
JP's decision (2026-09-19) each run's
**issue title and GitHub issue URL are published**. The runs table is
`Issue · Ticket · State · Stage · Marker · Last activity · Restarts`, the Ticket cell links the
title to the issue, and timestamps read like `Sat 19 Sep, 14:05` in Europe/Madrid time
(`/status.json` keeps the raw ISO UTC strings).

- `runs[].title` is the one free-text field that reaches storage: whitespace/control characters
  collapsed, capped at 140 code points, HTML-escaped at render.
- `runs[].url` is kept only if it is exactly `https://github.com/<owner>/<repo>/issues/<n>`;
  `render.js` re-checks it before emitting an `href`.
- Both are optional: a host that sends neither still validates and renders an empty Ticket cell.
- `STATUS_REPO_ALIASES` on the host still populates `runs[].repo` in the payload and
  `/status.json`, but the alias is no longer shown in the HTML table.

### Status groups (issue #62)

The page shows the two host health blocks (name, badge, last seen, capacity), then **one row per
ticket** in seven groups, each an `<h2>` with a count (`Running (4)`). `src/group.js`
(`groupTickets`) is a pure function: tickets are keyed on `url` (else `repo#issue`); among a
ticket's `runs[]` rows across both hosts the latest `last_activity_at` wins (missing loses, tie →
Mac). The first matching rule decides the group:

1. winning run `running` → **Running**
2. key in any `completed[]` (closed within 7 days) → **Done**
3. key in any `approved[]` → **Approved, waiting for a slot**
4. winning run `queued` → **Queued**
5. key in any `staging[]` → **On staging (awaiting production)**
6. winning run `restarting` → **Running** (state cell reads `restarting`)
7. winning run `held` with marker `MOCKUPS PENDING APPROVAL`, `AWAITING GO`,
   `EFFORT APPROVAL NEEDED` or `BLOCKED` → **Needs JP**, unless demoted to **Parked** by any of
   (issue #139):
   - **answered**: host set `parked_reason: "answered"` — a later `**[jp]` or `**[delivery-lead]`
     (legacy: `**[project-manager]`) comment (not a NOTE from the delivery lead) after the gate comment;
   - **out of scope**: host set `parked_reason: "out_of_scope"` — repo not in `DISPATCH_REPOS` ∪
     `SCAN_ONLY_REPOS`;
   - **stale**: `max(gate_at, last_activity_at)` older than 14 days (missing `gate_at` falls back to
     `last_activity_at`; both missing → stays); applied by `group.js`.
   - **auto retry** (issue #250): host set `parked_reason: "auto_retry"` — a `BLOCKED` whose `Blocked on:`
     class is not JP-only (`ci_pending`, `ci_red`, `merge_conflict`, `dependency`, `unsupported_project`,
     `other`); the supervisor re-checks and relaunches it itself. A missing or unparsable class stays Needs JP.
   (A closed or released issue is already **Done**.)

   Before rule 7 (issue #250): a `held` run whose marker is `DEPLOYED`, `DEPLOYED TO STAGING`, `APPLIED` or
   `SPLIT`, or whose key is in any `completed[]` (even past the 7-day Done window), is dropped from Needs JP and
   Parked (Done if still inside the window, else omitted).
8. any other `held` → **Parked** (a `BLOCKED` answered by `DECISION` / `JP CONFIRMED` lands here)

A row demoted by rule 7 is exempt from Parked's 7-day hide; Parked's cap of 10 still applies.

Order: newest first (`last_activity_at`; `updated_at` for Approved / On staging; `closed_at` for
Done; missing last). Caps: Running and Queued uncapped; Approved 20; Needs JP 20 (ages out after 14 days, see rule 7);
On staging 60; Parked 10 and hidden once its last activity is older than 7 days; Done 20 within
7 days. Columns: Running / Queued / Parked `Issue · Ticket · Host · State · Stage ·
Marker · Last activity · Restarts`; Approved / On staging `Issue · Ticket · Updated`; Done
`Issue · Ticket · Closed · Release · Final marker`; Needs JP adds a `Needs` column after Ticket
(`Issue · Ticket · Needs · Host · …`). An empty group reads `(0)` and one `none` row.

Needs JP is grouped by (`repo`, `milestone`) (issue #140), from the optional `runs[].milestone`
key (a non-version GitHub milestone title, ≤ 60 chars matching `^[\w .,()&/+:-]+$`; anything else
is omitted; a missing milestone is **no release**). Groups are ordered by waiting rows (counted
before the cap) descending, ties by repo alias then milestone, "no release" last; rows within a
group newest first; the 20-row cap applies after that ordering. Each group has a header row
`<milestone or no release> (<repo>) — <n> waiting` (n = rows shown after the cap; a group fully
cut by the cap gets none). Other groups are unchanged.

Payload (`v` stays 1, every new key optional; the host half is #65):

- `staging[]` (first 60 valid kept) and `approved[]` (first 20): `{repo, issue, title?, url?,
  updated_at?}`, sanitised by reconstruction (`issue` 1–999999 required else the item is dropped;
  `updated_at` ISO-8601 Z else omitted). Absent or non-array → `[]`.
- `runs[].needs` (one of `mockups skipped (default or JP)` (display only, not a gate), `Approve mockups`, `Say go`, `Approve effort`, `Missing credential`,
  `Decision needed`; `BLOCKED` → `Missing credential` when its `Blocked on:` line matches
  `credential|token|secret|api key|password|access`), `runs[].gate_at` (ISO-8601 Z), `runs[].answered_at` (ISO-8601 Z, #780: JP's answer is on the issue and no relaunch has used it yet; the unowned-tickets alert treats it as owned for 10 minutes) and
  `runs[].parked_reason` (`answered` | `out_of_scope` | `auto_retry`) and `runs[].block_class` (fixed class, shown on
  Parked rows as `CI/billing`, `merge conflict`, `waiting on dependency` or `other` in the Marker cell): all optional, unknown values dropped, no
  comment text is ever published. An old payload without them renders an empty `Needs` cell.
- `completed[].release`, kept only if it matches `^v\d+\.\d+\.\d+$`.
- `DECISION` and `JP CONFIRMED` are known markers.
- The beat body cap is **128 KB** (`131072` bytes → `204`, one more → `413`).

Host half (issue #65): `reconcile-status.sh` also fetches, for every repo in `DISPATCH_REPOS` ∪
`SCAN_ONLY_REPOS` (each once), the open issues with milestone `staging` and the open `agent-go`
issues, writes them to `$PIPE/status-staging.json` / `status-approved.json` (a failed call keeps
that repo's previous entries) and the network-free builder publishes them as `staging[]` and
`approved[]` (newest `updated_at` first, caps 60 / 20, title ≤ 140 chars). A ticket whose GitHub
milestone is a release (`vX.Y.Z`) counts as released even while its issue is still open: the host
treats it like a closed one (Done, with `completed[].release`). `runs[]` priority is
running, restarting, queued, held (newest activity first within a state), total cap 20; a non-running row
whose ticket is in the host's staging list is left out.

Completed-ticket source (issue #51):

- The host half is `skills/orchestrate/reconcile-status.sh`: a reconcile pass, run from the
  supervisor tick at most once per 600 s per host, that asks GitHub for each listed ticket's state,
  close time and latest routing marker and records them in local files. The reporter only reads
  those files (no network call).
- `completed[]` items are `{repo, issue, closed_at, title?, url?, marker?}`, sanitised by
  reconstruction like `runs[]` (`issue` 1–999999 and an ISO-8601 Z `closed_at` are required, more
  than 10 items keep the first 10, a non-array becomes `[]`). Payload `v` stays 1: an older Worker
  drops the key, a newer Worker renders a payload without it as an empty Done group.

## Alert banner (2026-11-19; part of #762)

One banner area at the top of `/`: the active pipeline alerts, each with a plain-language reason and a fix hint, or a small green
"All clear" line. Nothing shows before a host has reported. `src/alerts.js` (`deriveAlerts`, pure) computes them at render time from the
two stored host records, so there is no new GitHub call and no host-side age (a published age would change the heartbeat hash every tick
and use up the KV write budget). Tunables are constants at the top of `alerts.js`.

| Alert | Fires when | Data |
|---|---|---|
| Goal cannot be read (amber) | a host publishes `goal_stall[]` (a registry entry whose goal block cannot be read, or a project goal whose scope cannot be read, such as a closed project). Text: "<goal> cannot be read (reason); it is skipped, other goals unaffected". The goal blocks nothing but itself: the queue goes on without it (JP, 2026-11-19) | `goal_stall[]` (optional key, `build-runs-json.py goalstall`: `goalqueue.json` + a bounded tail of `events.jsonl`) |
| GitHub login missing a permission (red, per host) | a host publishes a `goal_stall[]` entry of kind `token_scope` (`goal` = the host, `reason` = the missing scopes, `hint` = the fix command): that host's gh token lost a scope the pipeline needs, so goals cannot be read or closed there. Read from every live host, not only the goal snapshot's | `goal_stall[]` (`build-runs-json.py goalstall`, from `$PIPE/gh-scope.alert-state`) |
| Goal queue stalled (red) | the goal-slot holder's `last_cycle_at` is older than `GOAL_STALL_HOURS` (6) with a goal queued | `goals[]` |
| Free slots while work waits (amber, per host) | `capacity.running < max` and the oldest `queued` run is older than `IDLE_SLOT_MINUTES` (10); approved tickets do not count | `capacity`, `runs[].started_at` (= queued_at) |
| Paused tickets nobody works on (amber) | held tickets that are waiting on JP, answered but not relaunched (`parked_reason: answered`, marker `DECISION`/`JP CONFIRMED`) or parked; not auto-retry, out-of-scope or finished ones. Count plus the first 6, each `#n first five words (why)` linked to the issue | `runs[]`, same winner and group rules as the status groups |
| Supervisor slow (amber, per host) | `sent_at - supervisor_last_tick` is over `TICK_SLOW_MINUTES` (15): the gap measured at report time, not `now - tick` (keep-alive lag would raise false alarms) | `sent_at`, `supervisor_last_tick` |
| Host not reporting (amber stale, red offline) | `received_at` older than the existing stale / offline thresholds. Stale stays amber in the alert list; offline shows in the big banner (since = last heartbeat, action "Wake the host and check its supervisor is running") and not in the list | `received_at` |
| Host cannot run agents (big red banner) | a live host publishes a `goal_stall[]` entry of kind `agents_down`: Claude logged out or its sign-in failed (action chosen by the host: VM "Log in on that host: claude auth login"; Mac "Renew the token on that Mac: run claude setup-token, then save it to ~/.claude/pipeline/oauth-token"), or a weekly / monthly spend limit (action "Wait for the reset or raise the limit"). Shown with host, since, duration, reason and action; it disappears by itself when the host publishes it no more | `goal_stall[]` (`build-runs-json.py goalstall`, from `$PIPE/agents-down.state`; `since` is constant for the outage, the duration is computed on the page) |

**Big banner (#837).** A host that cannot run agents or is offline is shown above every other alert in a large solid-red banner
(`data-testid="host-down-banner"`), one entry per host. These entries are not repeated in the alert list, and the page never says
"All clear" while one stands. A stale or offline host's old `agents_down` entry is ignored (the host is reported once).

A stale or offline host is reported once and its old data raises no other alert. The reporter publishes `goal_stall` only when non-empty;
`validate.js` rebuilds it (closed `kind` enum (`unreadable`, `project_error`, `token_scope`, `agents_down`), plain-text fields, max 5 entries; `agents_down` keeps an ISO `since` and drops a malformed one; `blocked` names, up to 10, are optional and no longer sent) and drops anything malformed.

## Backlog priority (reorder view)

JP's priority order for standalone (non-goal) open `agent-go` tickets across both hosts'
`DISPATCH_REPOS` ∪ `SCAN_ONLY_REPOS`. It only ever reorders standalone tickets among themselves —
the goals-first-then-fill-with-standalone-tickets dispatch logic, `MAX_CONCURRENT` and
`GOAL_SERIAL` are untouched, and a ticket carrying a `goal: <title>` label (goal-lib.sh's
`goal_label_name`) is never reordered by this feature.

- **Store.** `$PIPE/backlog-priority.json` on each host, `{"owner/repo#issue": <0-based rank>}`
  (lower rank = dispatched first). Source of truth is a single machine-managed GitHub issue (label
  `backlog-priority-registry`, body = a JSON array of keys in order) in `$GOAL_REGISTRY_REPO` —
  same pattern as the goal registry (goal-lib.sh: "A goal is a registry issue on GitHub ...;
  `$PIPE/goal-<id>.*` is only a host-local cache"). `skills/orchestrate/backlog-priority.sh pull`
  refreshes the cache (called from `reconcile-status.sh`'s pass, throttled the same way);
  `backlog-priority.sh set <owner/repo#issue>...` writes a new full order (registry issue, then
  the local cache) — this is the command the status page prints for JP to edit and run by hand.
- **Dispatch side** (`supervisor.sh`'s shared-dispatch step, around "5. Shared dispatch"): the
  per-repo candidate list is sorted today's way (milestone `vX.Y.Z` asc, then issue asc), then
  `skills/orchestrate/lib/backlog-sort.jq` reorders only the non-goal slots by stored rank
  (ranked first, lowest rank first; unranked after, in today's order) — a goal-labelled ticket's
  position in that sorted list is never touched. A missing or corrupt store (bad JSON, no entries
  for the repo) falls back to `{}`: dispatch for that repo is never aborted by it.
- **Display side.** `reconcile-status.sh` also refreshes `$PIPE/status-backlog.json` — open
  `agent-go` issues, minus anything carrying `agent-in-progress` or a `goal: ` label, for every
  repo in `DISPATCH_REPOS` ∪ `SCAN_ONLY_REPOS`. The network-free builder (`build-runs-json.py
  backlog`) turns that plus the local priority cache into the payload's `backlog[]`: `{repo, issue,
  title?, url?, rank?}` (cap 100; `rank` omitted when the ticket is untracked), ordered the same
  way as the dispatch side. The page merges both hosts' `backlog[]` by key (a repo in both hosts'
  scope can publish the same ticket twice) and renders a numbered table where each row is a native
  HTML5 drag source: drag a row by its handle to reorder it live in the table, or focus the handle
  (Tab) and press Arrow Up/Down to move it without a mouse. Either path POSTs the new order
  straight to `POST /backlog-priority` (same Google-SSO gate as every other human-facing route),
  which writes the registry issue via the GitHub REST API (`src/backlog-priority.js` — the Worker
  can't shell out to `gh`, so this is a second writer of the same issue `backlog-priority.sh`'s
  `set` writes, never a new primitive) and reloads the page on success. This needs the
  `GITHUB_TOKEN` secret (below); without it the drag/keyboard controls still render but a save
  503s. "Approved, waiting for a slot" excludes any ticket already shown here (see `group.js`'s
  dedup) so a standalone ticket never renders twice on the page.

## Infra hand-off contract (companion `infra` issue's job, not this one's)

1. Create a KV namespace and bind it as `STATUS` in `wrangler.jsonc`, replacing the placeholder
   `id`.
2. `wrangler secret put TOKEN_MAC` and `wrangler secret put TOKEN_VM` — one bearer token per
   host. Never pass these as CLI arguments or echo them; use the interactive prompt.
3. `wrangler deploy` to the free `*.workers.dev` subdomain (no custom domain, no paid plan) — a
   one-time manual deploy to get the Worker to exist. After that, the supervisor redeploys it (#778):
   on the one host with `STATUS_PAGE_DEPLOY_ENABLED=1` in `config.local.sh` (the host that holds the
   `wrangler login` or `CLOUDFLARE_API_TOKEN`), each tick runs `skills/orchestrate/status-page-deploy.sh`,
   which fetches `origin/main` and, when the `status-page/` tree differs from the last deployed one
   (`$PIPE/status-page-deploy/last-deployed-tree`), runs `npm install`, `npm test` and `wrangler deploy`
   in a throwaway worktree. Only a fully green run records the new tree; a failure alerts Slack once per
   tree per hour and retries. Results are in `~/logs/pipeline/status-page-deploy.log`. No GitHub Actions
   workflow and no Cloudflare Workers Builds git integration is involved (the earlier
   GitHub Actions deploy workflow has been dead since 2026-10-28).
4. Put the deployed URL in each host's `config.local.sh` as `STATUS_PUSH_URL`, and the matching
   token as `STATUS_PUSH_TOKEN` (host-side reporter, issue #10).

## Sign-in (Google OAuth, 2026-11-05)

`GET /`, `GET /status.json` and `GET /pipelines` require a signed-in, allowlisted Google
account. `POST /beat` (the pipeline hosts' heartbeat) is untouched — still bearer-token auth,
never a cookie.

**How it works** (`src/auth.js`, wired into `src/index.js`): a standard OAuth 2.0 Authorization
Code flow, no library. An unauthenticated GET on a protected route redirects (302) to `/login`,
which sets a short-lived, signed `oauth_state` cookie and redirects to Google. Google redirects
back to `/auth/callback?code=...&state=...`; the Worker checks `state` against the cookie
(CSRF), exchanges `code` for a token at Google's token endpoint, reads the signed-in email from
Google's userinfo endpoint, and — only if `email_verified` is true and the email (lowercased,
trimmed) is in the `ALLOWED_EMAILS` secret — issues a signed session cookie
(`email|expiresAtEpochSecs|hmacSha256Hex`, 30-day expiry, HttpOnly/Secure/SameSite=Lax) and
redirects to `/`. The allowlist is re-checked on every request, so removing an email from
`ALLOWED_EMAILS` revokes an already-issued cookie immediately, without rotating `SESSION_SECRET`.
Adding a second viewer is a one-line `ALLOWED_EMAILS` edit — no code change.

**This repo cannot create the Google OAuth client** — that needs JP's own GCP Console access.
Everything below is a one-time setup JP (or whoever JP delegates) does once this PR is open (the
redirect URI must exist before testing sign-in; the secrets must exist before this merges — see
the deploy note at the end):

1. **Create the OAuth client** — Google Cloud Console → APIs & Services → Credentials → Create
   Credentials → OAuth client ID → Application type **Web application**.
   - **Authorized redirect URI** (exact match, no trailing slash):
     `https://pipeline-status-jp.vercel.app/auth/callback` — the Vercel front in
     `vercel-proxy/`, which is the URL humans open and the Worker's `PUBLIC_ORIGIN`
     (`wrangler.jsonc`). The Worker's own `https://status-page.jpmoya.workers.dev/auth/callback`
     is registered too, but JP's ISP blocks the IPs `workers.dev` resolves to, so sign-in
     always returns to the Vercel host (2026-11-08, #614). Both are on the client now.
   - If prompted to configure the **OAuth consent screen** first: User type **External**,
     publish it to **Production** (not "Testing" — Testing restricts sign-in to a hand-picked
     test-user list, which defeats "adding a second viewer is a one-line secret change"). Scopes
     are just `openid` and `email` (also `.../auth/userinfo.email`) — at the time of writing
     that scope tier does not require Google's app-verification review, but re-check this against
     Google's current verification rules before publishing, since Google's policy here has
     changed before.
2. Copy the **Client ID** and **Client secret** Google shows you.
3. Set four Worker secrets from this directory (never paste values as CLI arguments — use the
   interactive prompt each `wrangler secret put` opens):
   ```
   wrangler secret put GOOGLE_CLIENT_ID
   wrangler secret put GOOGLE_CLIENT_SECRET
   wrangler secret put SESSION_SECRET      # any long random string, e.g. `openssl rand -hex 32`
   wrangler secret put ALLOWED_EMAILS      # start with just your own address
   ```
   `ALLOWED_EMAILS` is comma-separated (`you@example.com, someone-else@example.com`) — case and
   surrounding whitespace don't matter, both are normalised on every check.
4. **Set the secrets before merging this PR to `main`.** The Worker is redeployed by the supervisor
   step described in "Infra hand-off contract" above shortly after a change to `status-page/` reaches
   `main`. Secrets persist independently of a deploy, so setting them first means the human-facing
   routes work the moment this merges; merging first would lock out `/`, `/status.json` and
   `/pipelines` (not `/beat`) until the secrets are set.
5. Sign in once at `https://pipeline-status-jp.vercel.app/login` to confirm the redirect URI and
   the allowlist are both right.

A misconfigured or not-yet-set `GOOGLE_CLIENT_ID`/`SESSION_SECRET` makes `/login` and
`/auth/callback` fail closed with `503` rather than redirect with an empty `client_id`.

## Backlog reorder write path (`GITHUB_TOKEN` secret, needed for drag-and-drop reorder)

`POST /backlog-priority` (behind the same session-cookie gate as `/`, `/pipelines`,
`/status.json`) needs a GitHub token with permission to read and write issues on
`jpmoya/claude-agents` (the registry repo `backlog-priority.sh` also writes to). **JP needs to
set this — this PR does not and cannot create or see the token value:**

1. Create a fine-grained personal access token (GitHub → Settings → Developer settings →
   Personal access tokens → Fine-grained tokens) scoped to **only** the `jpmoya/claude-agents`
   repository, with repository permission **Issues: Read and write** and nothing else.
2. From this directory:
   ```
   wrangler secret put GITHUB_TOKEN
   ```
   (never paste the token as a CLI argument — use the interactive prompt).

Without this secret, the drag/keyboard reorder controls still render but a save fails with `503`
(JP falls back to the terminal `backlog-priority.sh set` command); nothing else on the page is
affected.

## Learnings tab

JP's personal `message-triage` agent (`~/.claude/agents/message-triage.md`, outside this repo)
keeps an append-only, plain-markdown bullet log of lessons learned from his edits
(`~/.claude/agents/message-triage-learnings.md`). This tab shows that log and lets JP edit or
delete entries from the browser — the status page's first non-pipeline data source.

The Worker can't reach JP's Mac filesystem, so this is a one-way sync, same shape as the
`POST /beat` heartbeat: `skills/orchestrate/push-learnings.sh` (called by `message-triage.md`
after it appends a new learning) POSTs the file's raw content to `POST /learnings/push`, bearer-
auth'd with the same `TOKEN_MAC`/`TOKEN_VM` secrets and rate limiter as `/beat` — a separate
secret would buy no real isolation (same Mac, same user, same readable config) and would mean one
more `wrangler secret put` to forget before this works. The Worker parses bullet lines
(`src/learnings.js`'s `parseLearningsMarkdown`) and merges them into KV key `learnings:entries`:
`{ entries: [{id, text, added_at}], seen: string[] }`. A line's exact text is added at most once
(tracked in `seen`, kept forever, even past an edit or delete) — that's what makes re-running the
push against the same, ever-growing append-only file safe: it can never re-add, or resurrect, a
line already seen.

`GET /learnings` (same Google-session-cookie gate as `/`, `/pipelines`) renders the `entries` list
with a "Learnings" nav link in the shared tab nav; each row is two plain HTML forms, no
JS — a textarea + Save posting to `POST /learnings/edit`, and a Delete button posting to
`POST /learnings/delete` (same session gate, 303 back to `/learnings`, 404 for an unknown id).
Both are display-only: they change what KV (and so the page) shows, never the Mac file, and never
touch `seen`, so the next push can't undo a delete or duplicate an edit. **This means deleting a
lesson here does not stop `message-triage` from applying it** — the agent still reads its own
file. Treat the page as a view/cleanup layer on top of the real log, not a way to retract a
lesson; edit the Mac file by hand (or change the agent's own editing habits) for that.
No new Worker secret or KV namespace: `/learnings/push` reuses `TOKEN_MAC`/`TOKEN_VM`, and
`learnings:entries` lives in the existing `STATUS` namespace.

## Pipelines tab (issue #273)

`GET /pipelines` is a static, server-rendered routing diagram (no JS, no KV access) with a
link in the shared tab nav. Data lives in `src/pipelines.js`; a condition with
`coming: true` renders a "coming" chip — flip the flag when the rule lands. The pipelines vitest
file fails if a stage name or condition drifts from `agents/*.md`. Render errors return 500 and call
`captureError` (release/environment/route tags; Slack via `SLACK_WEBHOOK_URL`, a no-op when unset).

## References tab (issue #887)

`GET /references` is a static, server-rendered list of reference links (no JS, no KV access, no external
fetches), behind the same Google-session gate as the other tabs and last in the nav. It currently lists one
link, "Pipeline Tick Flow" (a claude.ai artifact, opened in a new tab). Add links in `renderReferencesPage`
(`src/render.js`).

## Scheduled jobs (issue #756; Jobs tab, descriptions and Mac sources added in the follow-up)

The status page lists both hosts' scheduled jobs, so a failed or silent job (say a weekly scan that
stopped running) is visible where JP already looks. They live on their own tab, `GET /jobs` ("Jobs" in the
nav: Status | Pipelines | CI | Jobs | Learnings | Publishing | Insights | References), as one table "Scheduled jobs (n)"; with no jobs published
the tab shows "no scheduled-job data yet". The main page no longer carries the section.
Payload `v` stays **1**: `cron[]` is a new optional top-level key. An older Worker drops it, a newer
Worker renders a beat without it as the empty state, and a failed crontab read simply leaves the key out.

**Shape.** Each item is `{name, schedule, schedule_human, last_run, last_result, next_run}` plus two
optional keys, `description` and `source`:

| Field | Meaning |
|---|---|
| `name` | script basename without directory or extension (`layoff-scan-cron`); the one word after the script is appended when it is a plain lowercase slug (`run-pricing-agent.sh valley-view` becomes `run-pricing-agent-valley-view`); a launchd job is its label without the vendor prefix (`com.jp.clear-space` becomes `clear-space`); a desktop task is its directory name |
| `schedule` | the raw 5-field cron expression, or an `@special`: `@reboot`, `@daily`, ... for cron; for launchd a calendar interval as a cron expression (`1-59/2 * * * *`), `@every 900s` (`StartInterval`), `@reboot` (RunAtLoad only), `@keepalive`, `@calendar` (a calendar that is not cron-shaped); `@app` for a Claude desktop task (its schedule lives in the app and is not readable) |
| `schedule_human` | short reading, e.g. `Mondays at 13:00`, `Every 5 minutes`; `Custom schedule` when not a common shape |
| `last_run` | ISO-8601 `...Z` of the newest file in `~/logs/<name>/`, or (launchd only) the mtime of the plist's `StandardOutPath` / `StandardErrorPath`, or `null` |
| `last_result` | `ok` \| `failed` \| `unknown`; only ever read from `~/logs/<name>/` (a plist's log path gives a time, never a result) |
| `next_run` | next fire time computed in the host's timezone, emitted as ISO-8601 `...Z`; for `@every` the last run plus the interval; `null` for `@reboot`, `@keepalive`, `@app` |
| `description` | optional, "What it does" (see below), at most 140 characters |
| `source` | optional, `cron` \| `launchd` \| `desktop`; absent means `cron`. The tab's Host column reads `Mac · launchd`, `VM · cron`, ... (Mac or VM from which host published the item) |

**Host half** (`skills/orchestrate/report-status.sh` runs `crontab -l`; `build-runs-json.py cron` does the rest).
Crontab: comments, blank lines, env lines and malformed lines are skipped, `@reboot`/`@daily`-style specials are
kept. **macOS only** (skipped on Linux, and when `STATUS_LAUNCHD_DIR` / `STATUS_DESKTOP_TASKS_DIR` is set empty):
launchd jobs from `~/Library/LaunchAgents/com.jp.*`, `com.benjis.*`, `com.jpmoya.*`, `com.xaki.*` plists (Google,
homebrew and `.retired` ones are never read; a `Disabled` plist, or one with no calendar / interval / RunAtLoad /
KeepAlive, is skipped), and Claude desktop scheduled tasks from `~/.claude/scheduled-tasks/*/SKILL.md` (name and
frontmatter description only; the schedule is not readable from outside the app). At most 50 items in all, crontab
first. A crontab that cannot be read still lets the Mac collectors run; if nothing at all is found `cron` is omitted
and the beat never fails. A read or log-scan failure is logged in `report-status.log` and alerted once per 6 hours on
the existing Slack webhook (`route=status-reporter/cron`, with release and environment tags, never crontab text).

**Description.** Plain text read from the job's script when its path is absolute, `~/`- or `$HOME/`-based and the
real file is inside the user's home: an explicit `# desc: ...` line in the first 40 lines, else the first comment
line of the header after the shebang (lint pragmas, rules and usage lines such as `foo.sh [--flag]` are skipped).
Desktop tasks use the SKILL.md frontmatter `description`. It is whitespace-collapsed and capped at 140 characters
(an ellipsis when cut). It is dropped, never trimmed, when it holds markup characters, an `@`, a URL, a `~/` or
absolute path, a `KEY=value` assignment or a 32+ character token. No description (an empty cell) is normal.

**Result rule (fixed).** Take the newest file in `~/logs/<name>/` (by mtime). If one of its last 50 lines
matches `(?i)\b(error|failed|traceback|fatal)\b`, or the last line of the form `exit=<n>` / `exit code: <n>` /
`rc=<n>` has a non-zero `n`, the job is `failed`; otherwise `ok`. No log directory, or no files in it, is
`unknown`. The convention this relies on: a job named `foo.sh` logs into `~/logs/foo/`. A job run with an
argument looks in `~/logs/<script>-<arg>/` first, then only at files of `~/logs/<script>/` whose name contains the
argument; another argument's log is never borrowed.

**Privacy.** Only the script basename, one lowercase slug argument, the schedule and the filtered description are
published. Command lines, other arguments, `FOO=bar` env assignments, plist environment values, redirections, URLs,
log content, task bodies and file paths never are. The Worker (`src/validate.js`) rebuilds each item from
allow-listed fields (never spreads the input): `name` is trimmed, capped at 80 characters and limited to
`[A-Za-z0-9._-]`; `schedule` is capped at 60 characters and limited to cron characters; `schedule_human` is capped
at 80 and limited to plain text; `description` is collapsed, capped at 140 code points and dropped (item kept)
when it matches the unsafe patterns above; `source` outside the enum is dropped (item kept); a date that is not
ISO-8601 `Z` becomes `null`; `last_result` outside the enum becomes `unknown`; a non-array `cron` is `[]`; more
than 50 items keeps the first 50; unknown keys (a `command`, say) are dropped; an item whose `name` or `schedule`
fails its character set is dropped. `/status.json` echoes the sanitised list like every other host key.

**Write budget.** `last_run` and `next_run` are left out of the host's change hash (a `*/5` job would
otherwise change the payload every few minutes and spend the KV write budget); they ride the next push, at
most one keep-alive (10 minutes) later. A job appearing, vanishing or flipping `ok`/`failed` still pushes.

## Pending PRs tab

What is waiting for review: the open PRs of each repo in `scripts/ci-metrics.repos` (the committed cross-repo list
`ci-metrics.sh` and the CI queue collector read), one section per repo. It replaces the planned open-PR Slack digest;
nothing is posted to Slack.

`skills/orchestrate/push-pending-prs.sh` runs from the supervisor tick on the one host with `PENDING_PRS_PUSH_ENABLED=1`
(backgrounded, outside the tick lock, like `status-page-deploy.sh`). It throttles itself to one push per 3 h
(`PENDING_PRS_PUSH_INTERVAL_SECS`, retry after a failure every 30 min) and makes one `gh pr list --json
number,title,url,author,createdAt,isDraft,reviewDecision,statusCheckRollup` call per repo per push, at `GH_CLASS=optional`, so
no per-PR follow-up call. The check rollup is reduced on the host to one enum (`passing` | `failing` | `pending` | `none`; a
cancelled run is not a failure) and the review decision to `approved` | `changes_requested` | `review_required` | `none`; raw
check names never leave the host. If any repo's read fails, nothing is posted (a partial snapshot would wipe that repo's PRs).
`--dry-run` prints the snapshot without posting; `--now` skips the throttle.

`POST /prs/push` (bearer `TOKEN_MAC`/`TOKEN_VM`, same rate limiter as the other push routes) validates the body with
`validatePendingPrsSnapshot` (`src/validate.js`: 400 on a wrong shape or more than 30 repos, 413 over 256 KB; a bad repo or PR
entry is dropped, at most 100 PRs per repo, each PR URL must be that PR in that repo) and replaces KV key `prs:pending:items`
wholesale, never merged. About 8 writes a day against the KV free tier.

`GET /prs` (Google session, `no-store`) shows the summary ("N open PRs across M repos", update time in CET), then each repo
linked to its pulls page with its PR count and a table, oldest PR first: PR number and title linked to the PR (plus a draft
badge), author, CI, review and age. A repo with nothing open says "No open PRs."; before the first push the page says so. A
snapshot received 9 h or more ago (three missed runs) carries a stale badge. A render failure is captured (release,
environment, route `/prs`) and answered with a 500.

## Publishing tab

The content engine (`~/dev/benjis-content-engine`) turns a seed idea into a blog post and then into
social posts. This tab shows where each article sits in that pipeline and how many posts went to each
platform today against the one-post-per-platform-per-day cap, and it documents how the pipeline works.

The Mac pushes a JSON snapshot, the same one-way shape as `/learnings/push`: `pipeline/publishing_status_push.py`
(in the content engine repo) reads the per-article state files and POSTs the result to
`POST /publishing/push`, bearer-auth'd with `TOKEN_MAC`/`TOKEN_VM` and the same rate limiter. It takes the
URL and token from `STATUS_PUSH_URL` / `STATUS_PUSH_TOKEN` (the variables `push-learnings.sh` uses). The Worker
validates the body against `src/publishing.js` (400 on a wrong shape, 413 over 64 KB), drops anything outside
the contract, and stores it whole under KV key `publishing:status` (no new secret or namespace).

`GET /publishing` (same Google-session gate as `/learnings`, `no-store`) renders the stage flow (ideas and
research, draft, SEO/AEO check, hero image, website publish, Buffer queue, social posts) with each stage's
status, count and time; a per-platform table (LinkedIn, Facebook, Instagram) with today's sends against the
cap, last send and state; and the plain-language pipeline documentation. Before the first push it shows an
empty-state message. Nothing on the page is live: it shows the last snapshot, and its "as of" time says when
that was built. The push is run by hand (`--dry-run` prints the JSON without any network call; `--push` sends it).

## Insights queue tab

The backlog of insights waiting for blog-writer. `skills/orchestrate/push-insight-queue.sh` reads the ranked
topics in `benjis-content-engine/docs/research/seed-insights.md` and POSTs them to `POST /insights/queue/push`. Every
engine run (`content/engine/run-blog.sh`, before its gate) pushes it with `--all-ranked`, so all ranked topics are
queued after each content refresh; a topic without a seed example takes its question from the topic and its takeaway
from the angle, and a person approves it on this page
(bearer `TOKEN_MAC`/`TOKEN_VM`, same rate limiter; `--dry-run` prints the JSON with no network call). The push only
replaces the list of insights, under KV key `insights:queue:items`. Decisions live under a separate key,
`insights:queue:state`, written only by the decide and written routes, so a re-push never resets them.

`GET /insights/queue` (Google session, `no-store`) shows pending insights with Approve and Skip, approved
insights in writing order with Move up / Move down, and skipped insights in a collapsed list with Restore.
Each action is a plain form POST to `POST /insights/queue/decide` (session-gated, SameSite=Lax like
`/learnings/edit`, 303 back to the page). Body: `id`, `action` (`approve` | `skip` | `restore` | `reorder`), and
`direction` (`up` | `down`) for reorder. 400 for a malformed body, 404 for an unknown id, 409 for a transition
the state doesn't allow.

blog-writer reads from the approved queue only. `GET /insights/queue/next` (bearer) returns the first approved
insight in order as JSON, or 204 when nothing is approved. `POST /insights/queue/written` (bearer, `{"id": ...}`)
marks it written so it leaves the queue; it is idempotent. The source is `seed-insights.md` for now; the queue
switches to `content_items` when that table fills (see the Insights tab, #844).

**Brands (#874).** Each brand has its own queue and its own decisions. Every queue route takes an optional
brand: `?brand=<b>` on `GET /insights/queue`, `GET /insights/queue/next`, `POST /insights/queue/push` and
`POST /insights/queue/written`, and a hidden form field `brand` on `POST /insights/queue/decide` (the page puts it
in every form; the query string is read only when the form carries no `brand`). A brand must match
`^[a-z0-9][a-z0-9-]{0,31}$`, checked by pattern because the Worker cannot read the brand profiles. Anything else,
including an empty or repeated value, is a 400 with body `bad brand` and no KV write. Auth is checked first.

| Brand | Items key | State key |
|---|---|---|
| absent or `benjis` | `insights:queue:items` | `insights:queue:state` |
| any other `<b>` | `insights:queue:<b>:items` | `insights:queue:<b>:state` |

`skills/orchestrate/push-insight-queue.sh --brand <b>` pushes a brand's list (seed path from the brand profile's
`seed_file`; `?brand=<b>` is added only when `<b>` is not `benjis`), and the weekly blog run and blog-writer pass
`?brand=<b>` on `/next` and `/written`. `benjis` (or no brand) behaves exactly as before. The bundled seed fills and backfills the `benjis` queue only:
another brand with nothing pushed shows the empty queue and `/next` returns 204. There is no tab or link for
another brand; its page is reached by query string (`/insights/queue?brand=field-services`), names the brand in
the heading, and the decide redirect goes back to that URL. An invalid brand and a KV read or write failure on
a queue key are sent through `captureError` (`src/capture.js`, the existing `SLACK_WEBHOOK_URL`) with `release`,
`environment`, `route` and a `brand` tag (`invalid` for a rejected value, never the raw input); a KV failure
answers 500.
