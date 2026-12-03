// src/render.js — server-rendered HTML page. No JS emitted, no third-party resources.
//
// Mobile-first at 375px, prefers-color-scheme light/dark, inline <style>, <meta
// http-equiv="refresh" content="..."> driven by a page-refresh constant (AC15). Every value
// passes through esc() even though the payload is already enum-validated (defence in depth,
// tested directly per skills/quality-gate/SKILL.md).

import { isIssueUrl, isPrUrl } from "./validate.js";
import { isSafeCitationUrl } from "./insights.js";
import { groupTickets, buildBacklog } from "./group.js";
import { deriveAlerts } from "./alerts.js";
import { selectGoalSnapshot, formatAge } from "./goal-snapshot.js";
import { PIPELINES } from "./pipelines.js";
import { CI_QUEUE_CATEGORY_VOCAB } from "./vocab.js";
import { PENDING_PRS_STALE_SECS } from "./pending-prs.js";

// Auto-refresh interval in seconds. Must stay <= 30 (AC15). Grepped directly by tests.
export const PAGE_REFRESH_SECS = 20;

const HOST_LABELS = { mac: "Mac", vm: "VM" };

/** @param {unknown} value */
export function esc(value) {
  if (value === null || value === undefined) return "";
  return String(value).replace(/[&<>"']/g, (ch) => {
    switch (ch) {
      case "&":
        return "&amp;";
      case "<":
        return "&lt;";
      case ">":
        return "&gt;";
      case '"':
        return "&quot;";
      case "'":
        return "&#39;";
      default:
        return ch;
    }
  });
}

// en-US + formatToParts, never .format() or en-GB: en-GB renders September as "Sept" and
// .format() punctuation varies with the ICU version (issue #29).
const CET_FORMAT = new Intl.DateTimeFormat("en-US", {
  timeZone: "Europe/Madrid",
  weekday: "short",
  day: "numeric",
  month: "short",
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});

/**
 * ISO UTC string -> "Sat 19 Sep, 14:05" in Europe/Madrid (CET/CEST switches automatically).
 * Non-string, unparseable or missing input -> '' (never "Invalid Date").
 * @param {unknown} iso
 */
export function formatCet(iso) {
  if (typeof iso !== "string") return "";
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return "";
  const parts = {};
  for (const part of CET_FORMAT.formatToParts(new Date(ms)))
    parts[part.type] = part.value;
  return `${parts.weekday} ${parts.day} ${parts.month}, ${parts.hour}:${parts.minute}`;
}

/**
 * ISO UTC string -> "14:05" in Europe/Madrid (the page states times in CET). Unparseable -> ''.
 * @param {unknown} iso
 */
export function formatCetClock(iso) {
  if (typeof iso !== "string") return "";
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return "";
  const parts = {};
  for (const part of CET_FORMAT.formatToParts(new Date(ms)))
    parts[part.type] = part.value;
  return `${parts.hour}:${parts.minute}`;
}

/** Derives the live/stale/offline badge from `received_at` only (never `sent_at`). */
function computeBadge(receivedAt, thresholds, nowEpochSecs) {
  const receivedAtMs =
    typeof receivedAt === "string" ? Date.parse(receivedAt) : NaN;
  if (Number.isNaN(receivedAtMs)) return "offline";
  const ageSecs = nowEpochSecs - Math.floor(receivedAtMs / 1000);
  if (ageSecs >= thresholds.offlineSecs) return "offline";
  if (ageSecs >= thresholds.staleSecs) return "stale";
  return "live";
}

/**
 * Ticket cell: title linked to the issue when `url` passes isIssueUrl (re-checked here — never
 * trust that the stored value was validated), plain-text title otherwise, empty without a title.
 */
function renderTicketCell(run) {
  if (typeof run.title !== "string" || run.title === "") return "";
  if (!isIssueUrl(run.url)) return esc(run.title);
  return `<a href="${esc(run.url)}" target="_blank" rel="noopener noreferrer">${esc(run.title)}</a>`;
}

const RUN_COLUMNS = [
  "Issue",
  "Ticket",
  "Host",
  "State",
  "Stage",
  "Marker",
  "Last activity",
  "Restarts",
];
const NEEDS_COLUMNS = [
  "Issue",
  "Ticket",
  "Needs",
  "Host",
  "State",
  "Stage",
  "Marker",
  "Last activity",
  "Restarts",
];
const LIST_COLUMNS = ["Issue", "Ticket", "Updated"];
const DONE_COLUMNS = ["Issue", "Ticket", "Closed", "Release", "Final marker"];

const runCells = (run) => [
  `#${esc(run.issue)}`,
  renderTicketCell(run),
  esc(HOST_LABELS[run.host] || run.host),
  esc(run.state),
  esc(run.stage),
  esc(run.marker),
  esc(formatCet(run.last_activity_at)),
  esc(run.restarts),
];
const needsCells = (run) => {
  const cells = runCells(run);
  cells.splice(2, 0, esc(run.needs));
  return cells;
};
const BLOCK_LABELS = {
  ci_pending: "CI/billing",
  ci_red: "CI/billing",
  merge_conflict: "merge conflict",
  dependency: "waiting on dependency",
  unsupported_project: "other",
  other: "other",
};
const parkedCells = (run) => {
  const cells = runCells(run);
  const label = BLOCK_LABELS[run.block_class];
  if (label) cells[5] = `${esc(run.marker)} — ${esc(label)}`; // fixed reason in the existing Marker cell
  return cells;
};
const listCells = (item) => [
  `#${esc(item.issue)}`,
  renderTicketCell(item),
  esc(formatCet(item.updated_at)),
];
const doneCells = (item) => [
  `#${esc(item.issue)}`,
  renderTicketCell(item),
  esc(formatCet(item.closed_at)),
  esc(item.release),
  esc(item.marker),
];

// Group heading -> table layout. Headings come from group.js; anything unlisted gets the run layout.
const LAYOUTS = {
  "Needs JP": { columns: NEEDS_COLUMNS, cells: needsCells },
  Parked: { columns: RUN_COLUMNS, cells: parkedCells },
  "Approved, waiting for a slot": { columns: LIST_COLUMNS, cells: listCells },
  "On staging (awaiting production)": {
    columns: LIST_COLUMNS,
    cells: listCells,
  },
  Done: { columns: DONE_COLUMNS, cells: doneCells },
};
const RUN_LAYOUT = { columns: RUN_COLUMNS, cells: runCells };

/** Zips column headers onto cell values as `<td data-label="...">` — the label a narrow-screen row stacks on. */
function tdsFor(columns, values) {
  return values
    .map((c, i) => `<td data-label="${esc(columns[i] ?? "")}">${c}</td>`)
    .join("");
}

function renderGroupSection(group) {
  const { columns, cells } = LAYOUTS[group.heading] || RUN_LAYOUT;
  const byMilestone = group.heading === "Needs JP";
  const label = (row) =>
    typeof row.milestone === "string" && row.milestone
      ? row.milestone
      : "no release";
  const sameGroup = (a, b) => label(a) === label(b) && a.repo === b.repo;
  const headerFor = (row, i) => {
    if (!byMilestone || (i > 0 && sameGroup(group.rows[i - 1], row))) return "";
    const n = group.rows.filter((r) => sameGroup(r, row)).length;
    return `<tr class="subhead"><td colspan="${columns.length}">${esc(`${label(row)} (${row.repo}) — ${n} waiting`)}</td></tr>`;
  };
  const rows = group.rows.length
    ? group.rows
        .map(
          (row, i) =>
            `${headerFor(row, i)}<tr>${tdsFor(columns, cells(row))}</tr>`,
        )
        .join("")
    : `<tr><td colspan="${columns.length}">none</td></tr>`;
  return `<section class="group">
    <h2>${esc(group.heading)} (${group.rows.length})</h2>
    <div class="table-scroll"><table>
      <tr class="cols">${columns.map((c) => `<th>${esc(c)}</th>`).join("")}</tr>
      <tbody>${rows}</tbody>
    </table></div>
  </section>`;
}

// ---- Scheduled jobs (issue #756): the hosts' optional `cron[]`, one table on the /jobs tab. Badge
// classes are the existing live (green) / offline (red) / nodata (grey) ones — no new colours.
const CRON_COLUMNS = ["Job", "What it does", "Host", "Schedule", "Last run", "Last result", "Next run"];
const CRON_RESULT_BADGE = { ok: "live", failed: "offline", unknown: "nodata" };
const CRON_HOST_LABEL = { mac: "Mac", vm: "VM" };
const CRON_SOURCES = ["cron", "launchd", "desktop"];

/** Both hosts' cron[] items (each tagged with its host key): failed first, then Mac before VM, then by name. Tolerates absent/odd shapes (old records). */
function buildCron(hosts) {
  const items = [];
  for (const hostKey of ["mac", "vm"]) {
    const host = hosts[hostKey];
    if (!host || !Array.isArray(host.cron)) continue;
    for (const item of host.cron) {
      if (item && typeof item === "object" && typeof item.name === "string")
        items.push({ item, hostKey });
    }
  }
  const failedRank = ({ item }) => (item.last_result === "failed" ? 0 : 1);
  const hostRank = ({ hostKey }) => (hostKey === "mac" ? 0 : 1);
  return items.sort(
    (a, b) =>
      failedRank(a) - failedRank(b) ||
      hostRank(a) - hostRank(b) ||
      (a.item.name < b.item.name ? -1 : a.item.name > b.item.name ? 1 : 0),
  );
}

function cronResult(item) {
  const result = Object.hasOwn(CRON_RESULT_BADGE, item.last_result)
    ? item.last_result
    : "unknown";
  return `<span class="badge ${CRON_RESULT_BADGE[result]}">${esc(result)}</span>`;
}

/** "Mac · launchd" / "VM · cron"; an item without a known source is a crontab job (beats from before the source field). */
function cronHostSource(item, hostKey) {
  const source = CRON_SOURCES.includes(item.source) ? item.source : "cron";
  return `${CRON_HOST_LABEL[hostKey]} &middot; ${esc(source)}`;
}

/** The "Scheduled jobs" section; "" (no section at all) when no host published any job. */
export function renderCronSection(hosts) {
  const items = buildCron(hosts);
  if (items.length === 0) return "";
  const rows = items
    .map(({ item, hostKey }) => {
      const schedule = item.schedule_human
        ? `${esc(item.schedule_human)} <small><code>${esc(item.schedule)}</code></small>`
        : `<code>${esc(item.schedule)}</code>`;
      const description =
        typeof item.description === "string" && item.description
          ? esc(item.description)
          : "—";
      return `<tr>${tdsFor(CRON_COLUMNS, [
        esc(item.name),
        description,
        cronHostSource(item, hostKey),
        schedule,
        esc(formatCet(item.last_run) || "never"),
        cronResult(item),
        esc(formatCet(item.next_run) || "—"),
      ])}</tr>`;
    })
    .join("");
  return `<section class="group cron">
    <h2>Scheduled jobs (${items.length})</h2>
    <div class="table-scroll"><table>
      <tr class="cols">${CRON_COLUMNS.map((c) => `<th>${esc(c)}</th>`).join("")}</tr>
      <tbody>${rows}</tbody>
    </table></div>
  </section>`;
}

const GOAL_STATE_LABELS = {
  waiting_jp: "waiting on JP",
  held: "held",
  running: "running",
  between_cycles: "between cycles",
  queued: "queued",
};
const GOAL_STATE_ORDER = [
  "waiting_jp",
  "held",
  "running",
  "between_cycles",
  "queued",
];
const GOAL_CLOSED_LABELS = { delivered: "delivered", stopped: "stopped" };
const GOALS_CLOSED_SHOWN = 5;

/** Plain-language meaning of each goal state, from goal-lib.sh / build-runs-json.py (the order shown in the Legend). */
export const GOAL_LEGEND = [
  [
    "running",
    "The delivery lead is working on the goal right now (its process is alive).",
  ],
  [
    "between cycles",
    "Started and not stuck, but no process is running at this moment; the next cycle picks it up.",
  ],
  [
    "waiting on JP",
    "No ticket can move on its own: the open ones wait on a decision or promotion only JP can give (mockup approval, go, or a promotion). Shown from the tickets themselves, even when no delivery lead is running.",
  ],
  [
    "held",
    "Stopped by itself after several cycles without progress; it needs a look before it resumes.",
  ],
  [
    "queued",
    "Registered but not started yet; the number is its place in the start order (1 = next). A GitHub project with no running goal yet also shows here, linked to the project.",
  ],
  ["delivered", "Finished: every ticket in the goal has shipped."],
  [
    "stopped",
    "Cancelled by hand with the stop command; it does not run again unless resumed.",
  ],
];

// Pulls "owner/repo#issue" out of a backlog row's `url` (already validated as a GitHub issue URL
// by validate.js's ISSUE_URL check) — the key backlog-priority.sh's `set` wants. `repo` on the row
// is only the published alias (never the real owner/repo), so the key must come from the URL.
const OWNER_REPO_ISSUE_RE =
  /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/issues\/(\d+)$/;
function backlogKeyOf(row) {
  const m = isIssueUrl(row.url) ? OWNER_REPO_ISSUE_RE.exec(row.url) : null;
  return m ? `${m[1]}#${m[2]}` : null;
}

// The real "owner/repo" for display, parsed from the same validated URL backlogKeyOf uses — never
// row.repo, which validate.js already collapsed to the published alias (or "other"). Falls back to
// that alias when the URL doesn't parse (no url, or not a github.com issue link).
function backlogRepoOf(row) {
  const key = backlogKeyOf(row);
  return key ? key.slice(0, key.indexOf("#")) : row.repo;
}

// The one <script> this page ships (grouped-render.test.js's "no third-party script" assertion
// was narrowed, not removed, to allow exactly this — see that test). Same-origin only, no
// external src. Each row is a native HTML5 drag source (plain draggable="true" + dragstart/
// dragover/drop, no library): dragging over another row moves the dragged row to that spot in
// the DOM live, so the row's own new position *is* the drop-landing indicator. A focusable
// per-row handle (.bp-handle) gives the same keyboard-only path dropped buttons used to: Arrow
// Up/Down while the handle has focus moves that row. Either path then POSTs the new order to
// POST /backlog-priority (same session-cookie gate as this page — see src/index.js) and reloads
// on success so the page reflects the saved order. A failed save never silently drops: it alerts
// and leaves the row order unsaved-but-displayed, which the reload-on-success (not
// reload-always) makes safe to retry.
const BACKLOG_REORDER_SCRIPT = `<script>
(function () {
  var body = document.getElementById("backlog-body");
  if (!body) return;
  function rows() { return Array.prototype.slice.call(body.querySelectorAll("tr[data-key]")); }
  function renumber() {
    rows().forEach(function (tr, i) {
      var rank = tr.querySelector(".bp-rank");
      if (rank) rank.textContent = String(i + 1);
    });
  }
  function save(order) {
    fetch("/backlog-priority", {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ keys: order }),
    }).then(function (res) {
      if (res.ok) { location.reload(); return; }
      alert("Could not save the new order (status " + res.status + "). Nothing changed yet.");
    }, function () {
      alert("Could not reach the server to save the new order. Nothing changed yet.");
    });
  }
  function commit() {
    renumber();
    save(rows().map(function (r) { return r.getAttribute("data-key"); }));
  }
  var dragging = null;
  body.addEventListener("dragstart", function (ev) {
    var tr = ev.target.closest ? ev.target.closest("tr[data-key]") : null;
    if (!tr) return;
    dragging = tr;
    tr.classList.add("bp-dragging");
    if (ev.dataTransfer) {
      ev.dataTransfer.effectAllowed = "move";
      try { ev.dataTransfer.setData("text/plain", tr.getAttribute("data-key") || ""); } catch (e) {}
    }
  });
  body.addEventListener("dragover", function (ev) {
    if (!dragging) return;
    ev.preventDefault();
    var tr = ev.target.closest ? ev.target.closest("tr[data-key]") : null;
    if (!tr || tr === dragging) return;
    var rect = tr.getBoundingClientRect();
    var before = ev.clientY - rect.top < rect.height / 2;
    if (before) body.insertBefore(dragging, tr);
    else body.insertBefore(dragging, tr.nextElementSibling);
  });
  body.addEventListener("drop", function (ev) {
    if (!dragging) return;
    ev.preventDefault();
    dragging.classList.remove("bp-dragging");
    dragging = null;
    commit();
  });
  body.addEventListener("dragend", function () {
    if (dragging) { dragging.classList.remove("bp-dragging"); dragging = null; }
  });
  body.addEventListener("keydown", function (ev) {
    if (ev.key !== "ArrowUp" && ev.key !== "ArrowDown") return;
    var handle = ev.target.closest ? ev.target.closest(".bp-handle") : null;
    if (!handle) return;
    var tr = handle.closest("tr[data-key]");
    if (!tr) return;
    var sib = ev.key === "ArrowUp" ? tr.previousElementSibling : tr.nextElementSibling;
    if (!sib) return;
    ev.preventDefault();
    if (ev.key === "ArrowUp") body.insertBefore(tr, sib);
    else body.insertBefore(sib, tr);
    commit();
    handle.focus();
  });
})();
</script>`;

/**
 * Tickets the daily Sentry launch cap is holding (#781), from each host's `sentry_cap` records, read straight from the
 * record (not from runs[], so the 20-run limit can never drop one). Per repo: the earliest reset among hosts (the first
 * host to free a place launches it) and the union of held tickets. A title is shown when the backlog row carries one.
 * Nothing held -> no section.
 */
function renderSentryCapSection(hosts) {
  const byRepo = new Map();
  for (const hostKey of ["mac", "vm"]) {
    const list = hosts[hostKey] && Array.isArray(hosts[hostKey].sentry_cap) ? hosts[hostKey].sentry_cap : [];
    for (const c of list) {
      if (!c || typeof c.repo !== "string" || !Array.isArray(c.held)) continue;
      const seen = byRepo.get(c.repo);
      if (!seen) byRepo.set(c.repo, { resets_at: c.resets_at, held: new Set(c.held) });
      else {
        if (Date.parse(c.resets_at) < Date.parse(seen.resets_at)) seen.resets_at = c.resets_at;
        for (const n of c.held) seen.held.add(n);
      }
    }
  }
  const titles = new Map(buildBacklog(hosts).map((row) => [backlogKeyOf(row), row]));
  const rows = [];
  for (const [repo, rec] of [...byRepo].sort((a, b) => a[0].localeCompare(b[0]))) {
    const clock = formatCetClock(rec.resets_at);
    const tag = `Held by Sentry cap, resets ${clock} CET`;
    for (const n of [...rec.held].sort((a, b) => a - b)) {
      const row = titles.get(`${repo}#${n}`);
      rows.push(`<tr><td data-label="Issue">#${esc(n)}</td><td data-label="Repo">${esc(repo)}</td><td data-label="Ticket">${row ? renderTicketCell(row) : ""}</td><td data-label="State"><span class="badge goal-held sentry-cap-tag">${esc(tag)}</span></td></tr>`);
    }
  }
  if (rows.length === 0) return "";
  return `<section class="group sentry-cap">
    <h2>Held by Sentry cap (${rows.length})</h2>
    <p class="backlog-help">Automatically released Sentry tickets wait here once the repo's daily launch limit is used. They start by themselves when a place frees up. A ticket marked <code>ci-critical</code> is never held.</p>
    <div class="table-scroll"><table>
      <tr class="cols"><th>Issue</th><th>Repo</th><th>Ticket</th><th>State</th></tr>
      <tbody>${rows.join("")}</tbody>
    </table></div>
  </section>`;
}

/**
 * Backlog priority (reorder view): lists every standalone (non-goal) open `agent-go` ticket in
 * today's dispatch order (JP's stored rank first, lowest rank first; unranked tickets after, by
 * issue number). Each row is a drag-and-drop source with a focusable handle (BACKLOG_REORDER_SCRIPT)
 * that reorders in the browser (mouse drag, or Arrow Up/Down with the handle focused) and saves
 * immediately via POST /backlog-priority.
 */
function renderBacklogSection(hosts) {
  const rows = buildBacklog(hosts);
  const body = rows.length
    ? rows
        .map((row, i) => {
          const key = backlogKeyOf(row);
          const handle = key
            ? `<span class="bp-handle" tabindex="0" role="button" aria-label="Reorder this row; press Arrow Up or Arrow Down to move it">⠿</span>`
            : "";
          return `<tr${key ? ` draggable="true" data-key="${esc(key)}"` : ""}><td data-label="#" class="bp-rank">${i + 1}</td><td data-label="Issue">#${esc(row.issue)}</td><td data-label="Repo">${esc(backlogRepoOf(row))}</td><td data-label="Ticket">${renderTicketCell(row)}</td><td data-label="Reorder" class="bp-controls">${handle}</td></tr>`;
        })
        .join("")
    : `<tr><td colspan="5">none</td></tr>`;
  const hasKeys = rows.some((row) => backlogKeyOf(row) !== null);
  return `<section class="group backlog">
    <h2>Backlog priority (${rows.length})</h2>
    <p class="backlog-help">Standalone (non-goal) <code>agent-go</code> tickets, in today's dispatch order. Dispatch picks
      one repo at a time (config order), so this order only matters between tickets of the <strong>same</strong> repo.
      Drag a row by its handle to reorder it (or focus the handle and press Arrow Up/Down) — it saves right away.</p>
    <div class="table-scroll"><table>
      <tr class="cols"><th>#</th><th>Issue</th><th>Repo</th><th>Ticket</th><th></th></tr>
      <tbody id="backlog-body">${body}</tbody>
    </table></div>
    ${hasKeys ? BACKLOG_REORDER_SCRIPT : ""}
  </section>`;
}

/** The status groups (the Scheduled jobs section lives on /jobs, the CI queue on /ci). */
function renderGroupSections(hosts, nowEpochSecs) {
  return groupTickets(hosts, nowEpochSecs)
    .map((group) => renderGroupSection(group))
    .join("");
}

function renderLegend() {
  const items = GOAL_LEGEND.map(
    ([k, v]) => `<dt>${esc(k)}</dt><dd>${esc(v)}</dd>`,
  ).join("");
  return `<section class="group legend">
    <h2>Legend</h2>
    <h3>Goal states</h3>
    <dl>${items}</dl>
  </section>`;
}

/** A goal's name, linked to its ticket search / milestone / issue (already validated by validate.js as a github.com URL). */
function goalName(g, text) {
  const name = esc(text);
  return typeof g.url === "string" && g.url.startsWith("https://github.com/")
    ? `<a href="${esc(g.url)}" target="_blank" rel="noopener">${name}</a>`
    : name;
}
const GOAL_COLUMNS = [
  "Priority",
  "Goal",
  "Host",
  "State",
  "Delivered",
  "Last cycle",
];

/**
 * True when report `a` of a goal beats report `b`: a started goal beats a queued one (a stale queue view), then the goal's
 * own host's report, then a queued report that carries the pause reason (#320: only the Mac knows it is on battery),
 * then — when both hosts claim the goal (a goal with tickets on both) — the more active state (running, then waiting
 * on JP, held, between cycles), then the newer received_at. Without the state step each host's push won in turn and
 * the row flip-flopped between reports.
 */
const OWNER_STATE_RANK = ["running", "waiting_jp", "held", "between_cycles"];
function beats(a, b) {
  const started = (c) => (c.goal.state === "queued" ? 0 : 1);
  if (started(a) !== started(b)) return started(a) > started(b);
  if (a.own !== b.own) return a.own;
  const paused = (c) => (c.goal.paused ? 1 : 0);
  if (paused(a) !== paused(b)) return paused(a) > paused(b);
  if (a.own && b.own) {
    const r = (c) => {
      const i = OWNER_STATE_RANK.indexOf(c.goal.state);
      return i === -1 ? OWNER_STATE_RANK.length : i;
    };
    if (r(a) !== r(b)) return r(a) < r(b);
  }
  return a.receivedMs > b.receivedMs;
}

/** Merges both hosts' goals: one entry per id — see beats(). */
function mergeGoals(hosts) {
  const winners = new Map();
  for (const hostKey of ["mac", "vm"]) {
    const rec = hosts[hostKey];
    if (!rec || !Array.isArray(rec.goals)) continue;
    const at = Date.parse(rec.received_at);
    const receivedMs = Number.isNaN(at) ? 0 : at;
    for (const g of rec.goals) {
      if (!g || typeof g !== "object" || typeof g.id !== "string") continue;
      const cand = { goal: g, own: g.host === hostKey, receivedMs };
      const cur = winners.get(g.id);
      if (!cur || beats(cand, cur)) winners.set(g.id, cand);
    }
  }
  return sortGoals([...winners.values()].map((w) => w.goal));
}

/** The registry's own order (see mergeGoals), shared by the old per-host merge and the one-snapshot list. */
function sortGoals(list) {
  const rank = (g) => {
    const i = GOAL_STATE_ORDER.indexOf(g.state);
    return i === -1 ? GOAL_STATE_ORDER.length : i;
  };
  return [...list]
    .sort(
      (a, b) =>
        (Number.isInteger(a.priority) ? a.priority : 1e9) -
          (Number.isInteger(b.priority) ? b.priority : 1e9) ||
        // the registry's own key (goal-lib's queue order): priority, then the block's order (the registry issue number), then issue number
        (Number.isInteger(a.order) ? a.order : 1e9) - (Number.isInteger(b.order) ? b.order : 1e9) ||
        rank(a) - rank(b) ||
        (a.state === "queued" && b.state === "queued"
          ? (a.queue_pos || 0) - (b.queue_pos || 0)
          : 0) ||
        (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
    );
}

/** "queued #2" for a queued goal (position in the queue, 1 = next), else the plain state label. */
function goalStateText(g) {
  const label = GOAL_STATE_LABELS[g.state] || g.state;
  return g.state === "queued" && Number.isInteger(g.queue_pos)
    ? `${label} #${g.queue_pos}`
    : label;
}

/** The goal-slot icons (inline SVG, currentColor so they follow the badge colour in light and dark): a padlock for the goal that HOLDS the
 *  one goal slot (GOAL_SERIAL=1, one goal at a time across both hosts), an hourglass for a queued goal WAITING for it, two parallel arrows for a
 *  goal that RUNS ALONGSIDE (slot-exempt: the standing feedback goals). */
const slotSvg = (inner) =>
  `<svg class="slot-icon" viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false">${inner}</svg>`;
const SLOT_ICONS = {
  holds: slotSvg('<rect x="3" y="7" width="10" height="7" rx="1.5"/><path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2"/>'),
  waits: slotSvg('<path d="M4 2h8M4 14h8M5 2c0 3.2 3 4.2 3 6s-3 2.8-3 6M11 2c0 3.2-3 4.2-3 6s3 2.8 3 6"/>'),
  alongside: slotSvg('<path d="M2 5h11M2 11h11"/><path d="M10.5 2.8 13.5 5l-3 2.2M10.5 8.8 13.5 11l-3 2.2"/>'),
};
const SLOT_LABELS = { holds: "HOLDS GOAL SLOT", waits: "waiting for slot", alongside: "runs alongside" };
const SLOT_TIPS = {
  holds: "Holds the goal slot: only one goal runs at a time across both hosts, and this is the one",
  waits: "Waiting for the goal slot: starts when the goal holding it finishes, is stopped, is held or waits on JP",
  alongside: "Runs alongside: a standing feedback goal never holds or waits for the goal slot",
};

/** Where the goal stands on the one goal slot (GOAL_SERIAL=1): "HOLDS GOAL SLOT · Mac" on the goal that holds it, a muted "waiting for slot"
 *  on a queued goal, "runs alongside" on a slot-exempt (feedback) goal, each with its icon and a tooltip. Nothing when the reporter did not say. */
function slotBadge(g) {
  if (!Object.hasOwn(SLOT_LABELS, g.slot)) return "";
  const host = g.slot === "holds" ? HOST_LABELS[g.host] || g.host : "";
  const tip = host ? `${SLOT_TIPS.holds} (running on the ${host})` : SLOT_TIPS[g.slot];
  return `<br><span class="badge slot-${g.slot}" title="${esc(tip)}">${SLOT_ICONS[g.slot]}<span>${SLOT_LABELS[g.slot]}${host ? ` · ${esc(host)}` : ""}</span></span>`;
}

/** The legend of the three slot icons, shown above the Goals table whenever a goal carries a slot state. */
function slotLegend(goals) {
  if (!goals.some((g) => Object.hasOwn(SLOT_LABELS, g.slot))) return "";
  const keys = ["holds", "waits", "alongside"]
    .map((k) => `<span class="slot-key" title="${esc(SLOT_TIPS[k])}"><span class="badge slot-${k}">${SLOT_ICONS[k]}</span> ${esc(SLOT_LABELS[k])}</span>`)
    .join("");
  return `<p class="slot-legend" aria-label="Goal slot legend">${keys}</p>`;
}

/** Compact list of the most recent closed goals: "Title (repos) — delivered, 20 Sep". */
function renderClosedGoals(closed) {
  if (closed.length === 0) return "";
  const recent = [...closed]
    .sort(
      (a, b) =>
        (b.closed_at || "").localeCompare(a.closed_at || "") ||
        (a.id < b.id ? -1 : 1),
    )
    .slice(0, GOALS_CLOSED_SHOWN);
  const items = recent
    .map((g) => {
      const name = goalName(g, g.title || g.spec);
      const when = g.closed_at ? `, ${esc(formatCet(g.closed_at))}` : "";
      return `<li>${name} — <span class="badge goal-${esc(g.state)}">${esc(GOAL_CLOSED_LABELS[g.state])}</span>${when}</li>`;
    })
    .join("");
  return `<div class="goals-closed"><h3>Recently closed</h3><ul>${items}</ul></div>`;
}

/** Under the Goals heading (#795): which host's goal list this is and how old, or why there is none. Nothing for old beats. */
function goalsSourceLine(sel) {
  if (sel.mode === "snapshot")
    return `<p class="goals-source" style="font-size:0.8rem;color:var(--muted);margin:0 0 0.75rem">From the ${esc(HOST_LABELS[sel.key])} · registry read ${esc(formatAge(sel.ageSecs))} ago</p>`;
  if (sel.mode === "stale")
    return `<p class="goals-source goals-source-stale" style="font-size:0.8rem;color:var(--amber);margin:0 0 0.75rem">No host has a current goal list${sel.key ? ` (the newest, from the ${esc(HOST_LABELS[sel.key])}, is ${esc(formatAge(sel.ageSecs))} old)` : ""}, so no goals are shown.</p>`;
  return "";
}

function renderGoalsSection(hosts, thresholds, nowEpochSecs) {
  // #795: the goal list comes from ONE host's fresh snapshot; beats from old reporters (no goals_as_of anywhere) keep the per-host merge
  const sel = selectGoalSnapshot(hosts, thresholds, nowEpochSecs);
  const all = sel.mode === "legacy" ? mergeGoals(hosts) : sel.mode === "snapshot" ? sortGoals(sel.goals) : [];
  const closed = all.filter((g) => g.state in GOAL_CLOSED_LABELS);
  // a slot-exempt (standing feedback) goal runs alongside the queue: it is listed after the priority-ordered goals, with no priority number
  const live = all.filter((g) => !(g.state in GOAL_CLOSED_LABELS));
  const goals = [...live.filter((g) => g.slot !== "alongside"), ...live.filter((g) => g.slot === "alongside")];
  if (all.length === 0 && sel.mode !== "stale") return "";
  const delivered = (g) =>
    Number.isInteger(g.scope_delivered) && Number.isInteger(g.scope_total)
      ? `${g.scope_delivered}/${g.scope_total}`
      : "–";
  // a cross-repo label goal (#319) shows its title, repos and order; a v1 goal its spec
  const goalCell = (g) =>
    g.title
      ? `<strong>${goalName(g, g.title)}</strong><br><small>${esc((g.repos || []).join(", "))}${Number.isInteger(g.order) ? ` · order ${esc(String(g.order))}` : ""}</small>`
      : goalName(g, g.spec);
  // the number shown is the registry's own `priority` (the value `deliver.sh status` prints; lower starts first), not the row's place
  const cells = (g) => [
    esc(g.slot !== "alongside" && Number.isInteger(g.priority) ? String(g.priority) : "–"),
    goalCell(g),
    esc(HOST_LABELS[g.host] || g.host || "–"),
    `<span class="badge goal-${esc(g.state)}${g.state === "queued" ? " goal-between_cycles" : ""}">${esc(goalStateText(g))}</span>${slotBadge(g)}${g.paused ? `<br><small>paused: ${esc(g.paused)}</small>` : ""}`,
    esc(delivered(g)),
    esc(formatCet(g.last_cycle_at) || "–"),
  ];
  const rows = goals
    .map((g) => `<tr>${tdsFor(GOAL_COLUMNS, cells(g))}</tr>`)
    .join("");
  const table =
    goals.length === 0
      ? ""
      : `<div class="table-scroll"><table>
      <tr class="cols">${GOAL_COLUMNS.map((c) => `<th>${esc(c)}</th>`).join("")}</tr>
      <tbody>${rows}</tbody>
    </table></div>`;
  return `<section class="group">
    <h2>Goals</h2>
    ${goalsSourceLine(sel)}${slotLegend(goals)}${table}${renderClosedGoals(closed)}
  </section>`;
}

/** One alert: severity colour, one-line title, plain-language reason, fix hint, and (unowned tickets) a short linked list. Every value escaped. */
function renderAlert(a) {
  const items = Array.isArray(a.items) && a.items.length > 0
    ? `<ul>${a.items
        .map((it) => `<li>${isIssueUrl(it.url) ? `<a href="${esc(it.url)}" target="_blank" rel="noopener">${esc(it.text)}</a>` : esc(it.text)}</li>`)
        .join("")}${a.more > 0 ? `<li>and ${esc(a.more)} more</li>` : ""}</ul>`
    : "";
  return `<li class="alert alert-${esc(a.severity)}" data-testid="alert" data-alert-id="${esc(a.id)}">
      <strong>${esc(a.title)}</strong>
      <span class="alert-detail">${esc(a.detail)}</span>${items}
      <span class="alert-hint">Fix: ${esc(a.hint)}</span>
    </li>`;
}

/** The big solid-red banner (#837): one entry per host that cannot run agents or is offline: host, reason, since when, one action. */
function renderHostDown(entries) {
  if (entries.length === 0) return "";
  const items = entries
    .map((a) => {
      const at = formatCet(a.down.since);
      const since = at
        ? `Since ${esc(at)} (${esc(a.down.duration)})`
        : "Since an unknown time";
      return `<div class="host-down-entry" data-testid="host-down-entry" data-alert-id="${esc(a.id)}">
      <h2>${esc(a.title)}</h2>
      <p>${esc(a.detail)}</p>
      <p>${since}</p>
      <p class="host-down-action">${esc(a.hint)}</p>
    </div>`;
    })
    .join("");
  return `<section class="host-down" data-testid="host-down-banner" role="alert" aria-label="Hosts that cannot run agents">${items}</section>`;
}

/** The banner area at the top of the page: hosts that are down (big red), then every other active alert; a small green "all clear" line when there is neither. Nothing before any host has reported. */
function renderAlertsBanner(hosts, thresholds, nowEpochSecs) {
  if (!hosts.mac && !hosts.vm) return "";
  const all = deriveAlerts(hosts, thresholds, nowEpochSecs);
  if (all.length === 0) return `<p class="alerts-clear" data-testid="alerts-clear">All clear: no pipeline alerts.</p>`;
  const hostDown = renderHostDown(all.filter((a) => a.down));
  const alerts = all.filter((a) => !a.down);
  if (alerts.length === 0) return hostDown;
  const tone = alerts.some((a) => a.severity === "red") ? " alerts-red" : "";
  return `${hostDown}<section class="alerts${tone}" data-testid="pipeline-alerts" aria-label="Pipeline alerts">
    <h2>${esc(alerts.length)} pipeline ${alerts.length === 1 ? "alert" : "alerts"}</h2>
    <ul>${alerts.map(renderAlert).join("")}</ul>
  </section>`;
}

function renderHostSection(key, host, thresholds, nowEpochSecs) {
  const label = HOST_LABELS[key] || key;
  if (!host) {
    // A never-seen host is neither "live" nor "offline" — a distinct third state so the two
    // badge words stay reserved for hosts we've actually heard from.
    return `<section class="host">
      <h2>${esc(label)}</h2>
      <p class="badge nodata">no data yet</p>
    </section>`;
  }

  const badge = computeBadge(host.received_at, thresholds, nowEpochSecs);
  const capacity =
    host.capacity && typeof host.capacity === "object" ? host.capacity : {};

  return `<section class="host">
    <h2>${esc(label)} <span class="badge ${esc(badge)}">${esc(badge)}</span></h2>
    <p class="last-seen">Last seen: ${esc(formatCet(host.received_at))}</p>
    <p class="capacity">Capacity: running ${esc(capacity.running)} / max ${esc(capacity.max)} (queued ${esc(capacity.queued)})</p>
  </section>`;
}

// issue #644: human labels for #643's closed `ci_queue.categories[].key` / `.oldest.key`
// vocabulary. Anything not in the map (shouldn't happen — validate.js already rejects any key
// outside CI_QUEUE_CATEGORY_VOCAB) falls back to the "other" copy.
const CI_QUEUE_LABELS = {
  dependabot: "Dependabot PRs",
  deploy_release: "Release/deploy jobs",
  pr: "Other feature PRs",
  other: "Other",
};

const CI_BAR_HEIGHT = 18;
const CI_BAR_GAP = 10;
const CI_LABEL_WIDTH = 140;
const CI_BAR_MAX_WIDTH = 160;
const CI_CHART_WIDTH = CI_LABEL_WIDTH + CI_BAR_MAX_WIDTH + 40;

/**
 * One bar per non-zero category (AC4), in the fixed CI_QUEUE_CATEGORY_VOCAB order rather than
 * sorted by count — the page already reloads every PAGE_REFRESH_SECS, and sorting by count would
 * make the bars reshuffle on every reload. Width is proportional to the largest non-zero count
 * (AC2); '' (no chart at all) when every category is zero (AC4/AC5-adjacent: empty categories[]).
 */
function renderCiQueueChart(categories) {
  const byKey = new Map(
    (Array.isArray(categories) ? categories : []).map((c) => [c.key, c.count]),
  );
  const bars = CI_QUEUE_CATEGORY_VOCAB.map((key) => ({
    key,
    count: byKey.get(key) || 0,
  })).filter((c) => c.count > 0);
  if (bars.length === 0) return "";

  const maxCount = Math.max(...bars.map((b) => b.count));
  const height = bars.length * (CI_BAR_HEIGHT + CI_BAR_GAP);
  const summary = bars
    .map(
      (b) => `${CI_QUEUE_LABELS[b.key] || CI_QUEUE_LABELS.other}: ${b.count}`,
    )
    .join(", ");
  const rows = bars
    .map((b, i) => {
      const y = i * (CI_BAR_HEIGHT + CI_BAR_GAP);
      const width = Math.max(
        2,
        Math.round((b.count / maxCount) * CI_BAR_MAX_WIDTH),
      );
      const label = CI_QUEUE_LABELS[b.key] || CI_QUEUE_LABELS.other;
      return (
        `<g transform="translate(0, ${esc(y)})">` +
        `<text x="0" y="${esc(CI_BAR_HEIGHT - 5)}" class="ci-bar-label">${esc(label)}</text>` +
        `<rect x="${esc(CI_LABEL_WIDTH)}" y="0" width="${esc(width)}" height="${esc(CI_BAR_HEIGHT)}" class="ci-bar" data-key="${esc(b.key)}"></rect>` +
        `<text x="${esc(CI_LABEL_WIDTH + width + 6)}" y="${esc(CI_BAR_HEIGHT - 5)}" class="ci-bar-count">${esc(b.count)}</text>` +
        `</g>`
      );
    })
    .join("");
  return `<svg class="ci-chart" viewBox="0 0 ${esc(CI_CHART_WIDTH)} ${esc(height)}" width="${esc(CI_CHART_WIDTH)}" height="${esc(height)}" role="img" aria-label="${esc(`CI queue by category: ${summary}`)}" xmlns="http://www.w3.org/2000/svg">${rows}</svg>`;
}

/**
 * Pure duration formatter (issue #649 AC1) for the "waiting longest" tile: minutes -> one
 * compact token, never a bare "min" word. Three boundaries: under 60 min -> "<N>m"; under 24h
 * -> "<H>h <M>m"; 24h or more -> "<D>d <H>h". Input is coerced/clamped to a non-negative integer
 * first, so NaN/negative input (clock skew, bad data) can never render "-1m" or "NaNm".
 */
export function formatCiWaitDuration(mins) {
  const total = Math.max(0, Math.round(Number(mins) || 0));
  if (total < 60) return `${total}m`;
  const hours = Math.floor(total / 60);
  if (hours < 24) return `${hours}h ${total % 60}m`;
  const days = Math.floor(hours / 24);
  return `${days}d ${hours % 24}h`;
}

/**
 * The "waiting" tile (AC5, reworded per #649 AC2): a neutral "no jobs waiting" state when
 * `oldest` is null, otherwise a single sentence naming the category then the formatted duration
 * ("Longest wait: <label> — <duration>") — one `<div>`, not two disconnected stacked lines. Age
 * is computed at render time from `oldest.queued_at` vs `nowEpochSecs` — never stored
 * pre-formatted (#643) — clamped to >= 0 so host clock-skew (`queued_at` after `now`) never
 * renders a negative wait.
 */
function renderCiQueueWaitingTile(oldest, nowEpochSecs) {
  if (!oldest) {
    return `<div class="ci-tile"><div class="ci-tile-value ci-tile-sentence">No jobs waiting</div></div>`;
  }
  const queuedMs = Date.parse(oldest.queued_at);
  const waitSecs = Number.isNaN(queuedMs)
    ? 0
    : Math.max(0, nowEpochSecs - Math.floor(queuedMs / 1000));
  const duration = formatCiWaitDuration(waitSecs / 60);
  const label = CI_QUEUE_LABELS[oldest.key] || CI_QUEUE_LABELS.other;
  return `<div class="ci-tile"><div class="ci-tile-value ci-tile-sentence">Longest wait: ${esc(label)} &mdash; ${esc(duration)}</div></div>`;
}

/** Visible-but-never-silent offline note for the busy tile (AC3): "" when `runners_offline` is
 * absent/zero (old collector, or nothing offline), else " (<N> offline)" — never folded into the
 * busy/total ratio, which stays online-only capacity (#648). */
function renderCiOfflineNote(ciQueue) {
  const offline = ciQueue.runners_offline;
  if (typeof offline !== "number" || offline <= 0) return "";
  return ` <span class="ci-tile-note">(${esc(offline)} offline)</span>`;
}

/** "N" normally, "&ge;N" (rendered as the literal "≥N") when `truncated` is true (issue #663
 * AC2): the collector's own per-repo run-lookup cap dropped at least one repo's runs this cycle,
 * so `queued_total` is a known undercount, not a confident exact figure — never silently shown
 * as if it were exact. */
function renderCiQueuedTotal(ciQueue) {
  const prefix = ciQueue.truncated === true ? "≥" : "";
  return `${prefix}${esc(ciQueue.queued_total)}`;
}

function renderCiQueueTiles(ciQueue, nowEpochSecs) {
  return `<div class="ci-tiles">
    <div class="ci-tile"><div class="ci-tile-value">${renderCiQueuedTotal(ciQueue)}</div><div class="ci-tile-label">Jobs queued now</div></div>
    <div class="ci-tile"><div class="ci-tile-value">${esc(ciQueue.runners_busy)}/${esc(ciQueue.runners_total)}${renderCiOfflineNote(ciQueue)}</div><div class="ci-tile-label">Runner slots busy</div></div>
    ${renderCiQueueWaitingTile(ciQueue.oldest, nowEpochSecs)}
  </div>`;
}

/** Whichever host's `ci_queue` has the freshest `as_of` (AC3); null if neither host has one. */
function pickFreshestCiQueue(hosts) {
  let best = null;
  let bestMs = -Infinity;
  for (const key of ["mac", "vm"]) {
    const rec = hosts[key];
    const ciQueue = rec && rec.ci_queue;
    if (!ciQueue || typeof ciQueue !== "object") continue;
    const ms = Date.parse(ciQueue.as_of);
    if (Number.isNaN(ms)) continue;
    if (ms > bestMs) {
      bestMs = ms;
      best = ciQueue;
    }
  }
  return best ? { ciQueue: best, asOfMs: bestMs } : null;
}

/** The header badge for the CI-queue panel: a third state past `thresholds.offlineSecs` on top
 * of the existing "stale" badge (issue #663 AC1c) — "collector stopped since <ts>" instead of
 * "stale", reusing the existing `.badge offline` CSS (same red as a dead host, no new color).
 * Offline wins over stale (mutually exclusive, offline checked first) exactly like
 * `computeBadge`'s host badge above. "" (no badge) when the data is still live. */
function renderCiQueueBadge(ciQueue, ageSecs, thresholds) {
  if (ageSecs >= thresholds.offlineSecs) {
    return ` <span class="badge offline">collector stopped since ${esc(formatCet(ciQueue.as_of))}</span>`;
  }
  if (ageSecs >= thresholds.staleSecs) {
    return ` <span class="badge stale">stale</span>`;
  }
  return "";
}

/**
 * CI queue panel (issue #644): stat tiles + bar chart over #643's `ci_queue` beat field. Omitted
 * entirely when no host has ever sent `ci_queue` (AC1) — never a render error. Stale-marked
 * (AC6) using the same `thresholds.staleSecs` the host live/stale/offline badges already use
 * (reused rather than a new constant, per the ticket). Issue #663 AC1c adds the offline
 * ("collector stopped") state above that — see `renderCiQueueBadge`.
 */
export function renderCiQueuePanel(hosts, thresholds, nowEpochSecs) {
  const picked = pickFreshestCiQueue(hosts);
  if (!picked) return "";
  const { ciQueue, asOfMs } = picked;
  const ageSecs = nowEpochSecs - Math.floor(asOfMs / 1000);
  const chart = renderCiQueueChart(ciQueue.categories);
  return `<section class="group ci-queue">
    <h2>CI queue${renderCiQueueBadge(ciQueue, ageSecs, thresholds)}</h2>
    ${renderCiQueueTiles(ciQueue, nowEpochSecs)}
    ${chart}
  </section>`;
}

/** Runner status badge class/text (issue #649): three states, reusing the existing
 * `.badge` live/nodata/offline CSS rather than inventing new colors — `online: false` always
 * wins over `busy` (a dead/dropped runner is never shown as "busy"). */
const RUNNER_STATUS_BADGE_CLASS = { busy: "live", idle: "nodata", offline: "offline" };
function runnerStatus(runner) {
  if (!runner.online) return "offline";
  return runner.busy ? "busy" : "idle";
}

/** "<N>%" or "&mdash;" (not-yet-sampled runner, #648 AC7) — `=== null` check so `0` renders "0%", not the fallback. */
function renderUtilPct(pct) {
  return pct === null || pct === undefined ? "&mdash;" : `${esc(pct)}%`;
}

// Issue #655 AC A — "trustworthy" floors for the 24h/72h utilization claims: below these, a
// slot's sample history is too thin for the percentage to mean what it looks like it means.
const HISTORY_FLOOR_24H_SECS = 12 * 3600;
const HISTORY_FLOOR_72H_SECS = 24 * 3600;

/**
 * "" (no caveat) when `historySecs` is missing (pre-#655 payload), the util value itself is
 * null/undefined (the "&mdash;" fallback already says "no data" — AC A never piles a second
 * caveat on top of that), or the span has already cleared `floorSecs`. Otherwise a small
 * "(building — Nh collected)" note — hours floored, never rounded up, so it never overclaims.
 */
function renderHistoryBuildingNote(historySecs, pct, floorSecs) {
  if (typeof historySecs !== "number") return "";
  if (pct === null || pct === undefined) return "";
  if (historySecs >= floorSecs) return "";
  const hours = Math.floor(historySecs / 3600);
  return ` <span class="ci-util-building">(building &mdash; ${esc(hours)}h collected)</span>`;
}

const OWNER_REPO_RUN_RE = /^[\w.-]+\/[\w.-]+$/;

/**
 * Href for a busy runner's current job (issue #655 AC B): the PR link when `current_job.pr_url`
 * passes `isPrUrl` (re-checked here — never trust that the stored value was validated, same
 * defence-in-depth pattern as `renderTicketCell`'s `isIssueUrl` re-check above), else the Actions
 * run URL built from a re-validated `repo`/`run_id`, else `null` — never a fabricated/partial
 * href (AC B: "a busy runner with no matched job ... renders no link").
 */
function currentJobHref(currentJob) {
  if (!currentJob || typeof currentJob !== "object") return null;
  if (isPrUrl(currentJob.pr_url)) return currentJob.pr_url;
  const repo = currentJob.repo;
  const runId = currentJob.run_id;
  if (typeof repo !== "string" || !OWNER_REPO_RUN_RE.test(repo)) return null;
  if (typeof runId !== "number" || !Number.isInteger(runId) || runId <= 0) return null;
  return `https://github.com/${repo}/actions/runs/${runId}`;
}

/** "" (no link), or a same-tab-safe link to what a busy runner is currently executing. Gated on
 * `runnerStatus(r) === "busy"` (not raw `r.busy`) so an offline-but-busy row (online: false wins,
 * per `runnerStatus` above) never shows a link to a job that's no longer actually running. */
function renderCurrentJobLink(r) {
  if (runnerStatus(r) !== "busy") return "";
  const href = currentJobHref(r.current_job);
  if (href === null) return "";
  return ` <a href="${esc(href)}" target="_blank" rel="noopener noreferrer">running</a>`;
}

/**
 * Per-runner table (issue #649, the render consumer of #648's `ci_queue.runners[]`): name,
 * three-state status badge, 24h/72h utilization. The `prod_deploy`-role runner (the
 * `benjis-ci-prod-deploy`-labeled one) gets a distinct row class + badge so it reads as
 * unmistakable at a glance, per JP's request. A one-line general/prod-deploy capacity split is
 * shown below the table from `runners[]` itself (real data); a *queued-job* split by role isn't
 * available from this payload (`categories[]` keys on workflow name, not target runner label) —
 * see the PR description's noted follow-up limitation. "" (no section at all) when `runners` is
 * absent or empty (AC9) — never broken/empty table markup.
 *
 * Issue #655 adds two more things to each row: a "(building — Nh collected)" caveat next to a
 * util percentage still below its trustworthy sample-history floor (AC A), and a link next to a
 * busy runner's status to the PR/run it's currently executing (AC B).
 *
 * Issue #663 AC5 fixes two more disagreements: the pool-summary line below the table now counts
 * ONLINE runners only (matching the main "Runner slots busy" tile's own online-only denominator,
 * #648) — an offline runner still gets its own table row, it just no longer pads either pool's
 * count. Presence of the summary line itself still goes by the UNFILTERED list (any prod_deploy
 * runner at all, online or offline) so the summary never vanishes just because the one
 * prod_deploy runner happens to be offline right now. `runnersTotalSampled` (optional — older
 * collectors never send it) drives a "showing 30 of N" note next to the heading whenever
 * `runners[]` was actually capped (its length === MAX_CI_QUEUE_RUNNERS) and the pre-cap count is
 * known and bigger than what's shown (this is equivalent to "runners[] was actually capped",
 * since an uncapped `runners[]` always has runnersTotalSampled === runners.length).
 */
function renderCiRunnersSection(runners, runnersTotalSampled) {
  if (!Array.isArray(runners) || runners.length === 0) return "";
  const sampledNote =
    typeof runnersTotalSampled === "number" && runnersTotalSampled > runners.length
      ? ` <span class="ci-tile-note">showing ${esc(runners.length)} of ${esc(runnersTotalSampled)}</span>`
      : "";
  const rows = runners
    .map((r) => {
      const status = runnerStatus(r);
      const isProd = r.role === "prod_deploy";
      const prodBadge = isProd
        ? ` <span class="badge ci-role-prod">Prod deploy</span>`
        : "";
      const util24Note = renderHistoryBuildingNote(r.history_secs, r.util_24h_pct, HISTORY_FLOOR_24H_SECS);
      const util72Note = renderHistoryBuildingNote(r.history_secs, r.util_72h_pct, HISTORY_FLOOR_72H_SECS);
      const jobLink = renderCurrentJobLink(r);
      return `<tr${isProd ? ' class="ci-runner-prod"' : ""}><td data-label="Runner">${esc(r.name)}${prodBadge}</td><td data-label="Status"><span class="badge ${esc(RUNNER_STATUS_BADGE_CLASS[status])}">${esc(status)}</span>${jobLink}</td><td data-label="24h util">${renderUtilPct(r.util_24h_pct)}${util24Note}</td><td data-label="72h util">${renderUtilPct(r.util_72h_pct)}${util72Note}</td></tr>`;
    })
    .join("");
  // #663 AC5: the pool-split counts are online-only (matching the main tile's own denominator);
  // whether the summary line shows AT ALL still goes by the unfiltered list, so a prod_deploy
  // runner that's currently offline doesn't make the summary disappear entirely.
  const prodAny = runners.some((r) => r.role === "prod_deploy");
  const onlineRunners = runners.filter((r) => r.online === true);
  const prod = onlineRunners.filter((r) => r.role === "prod_deploy");
  const general = onlineRunners.filter((r) => r.role !== "prod_deploy");
  const poolLine = (label, list) =>
    `${esc(label)}: ${esc(list.filter((r) => r.busy).length)}/${esc(list.length)} busy`;
  const summary = prodAny
    ? `<p class="ci-pool-summary">${poolLine("General pool", general)} &middot; ${poolLine("Prod deploy", prod)}</p>`
    : "";
  return `<section class="group ci-runners">
    <h2>Runners${sampledNote}</h2>
    <div class="table-scroll"><table>
      <tr class="cols"><th>Runner</th><th>Status</th><th>24h util</th><th>72h util</th></tr>
      <tbody>${rows}</tbody>
    </table></div>
    ${summary}
  </section>`;
}

/** Nine-link nav ("Status" | "Pipelines" | "CI" | "Jobs" | "Pending PRs" | "Learnings" | "Publishing" | "Insights" | "References"); Insights goes to the queue page. The current page gets aria-current. */
export function renderNav(current) {
  const link = (href, label, key) =>
    `<a href="${href}"${current === key ? ' aria-current="page"' : ""}>${label}</a>`;
  return `<nav>${link("/", "Status", "status")} ${link("/pipelines", "Pipelines", "pipelines")} ${link("/ci", "CI", "ci")} ${link("/jobs", "Jobs", "jobs")} ${link("/prs", "Pending PRs", "prs")} ${link("/learnings", "Learnings", "learnings")} ${link("/publishing", "Publishing", "publishing")} ${link("/insights/queue", "Insights", "insights")} ${link("/references", "References", "references")}</nav>`;
}

export const ROOT_VARS_CSS = `  :root {
    color-scheme: light dark;
    --bg: #f7f8fa; --surface: #ffffff; --border: #e5e7eb; --text: #16181d; --muted: #6b7280;
    --accent: #4f46e5; --accent-soft: rgba(79, 70, 229, 0.1);
    --green: #16a34a; --green-soft: rgba(22, 163, 74, 0.12);
    --amber: #b45309; --amber-soft: rgba(217, 119, 6, 0.14);
    --red: #dc2626; --red-soft: rgba(220, 38, 38, 0.12);
    --gray: #6b7280; --gray-soft: rgba(107, 114, 128, 0.14);
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #0b0d10; --surface: #15181c; --border: #262a30; --text: #e6e8eb; --muted: #9aa1ab;
      --accent: #818cf8; --accent-soft: rgba(129, 140, 248, 0.16);
      --green: #4ade80; --green-soft: rgba(74, 222, 128, 0.14);
      --amber: #fbbf24; --amber-soft: rgba(251, 191, 36, 0.14);
      --red: #f87171; --red-soft: rgba(248, 113, 113, 0.14);
      --gray: #9aa1ab; --gray-soft: rgba(154, 161, 171, 0.14);
    }
  }
  * { box-sizing: border-box; }`;

export const NAV_CSS = `  nav { margin-bottom: 1.5rem; display: flex; flex-wrap: wrap; row-gap: 0.5rem; gap: 1.25rem; border-bottom: 1px solid var(--border); }
  nav a { padding: 0 0 0.6rem; color: var(--muted); text-decoration: none; font-weight: 500; font-size: 0.9rem; border-bottom: 2px solid transparent; margin-bottom: -1px; }
  nav a:hover { color: var(--text); }
  nav a[aria-current="page"] { color: var(--text); font-weight: 600; border-bottom-color: var(--accent); }`;

const CI_QUEUE_CSS = `  section.ci-queue h2 { display: flex; align-items: center; gap: 0.5rem; }
  .ci-tiles { display: flex; flex-wrap: wrap; gap: 0.75rem; margin: 0 0 1rem; }
  .ci-tile { flex: 1 1 8rem; min-width: 8rem; padding: 0.6rem 0.8rem; border-radius: 0.5rem; background: var(--bg); border: 1px solid var(--border); }
  .ci-tile-value { font-size: 1.3rem; font-weight: 700; }
  .ci-tile-value.ci-tile-sentence { font-size: 0.95rem; font-weight: 600; }
  .ci-tile-label { font-size: 0.75rem; color: var(--muted); margin-top: 0.15rem; }
  .ci-tile-note { font-size: 0.72rem; color: var(--muted); font-weight: 500; }
  .ci-chart { display: block; max-width: 100%; height: auto; }
  .ci-bar { fill: var(--accent); }
  .ci-bar-label { font-size: 11px; fill: var(--text); }
  .ci-bar-count { font-size: 11px; fill: var(--muted); }`;

// Issue #649: the prod-deploy runner row/badge stand out from the general pool at a glance, and
// the pool-split summary line under the table.
// Issue #655: the "building" sample-history caveat and the busy-runner job link read as
// secondary/muted text, never competing visually with the percentage or status badge itself.
const CI_RUNNERS_CSS = `  .badge.ci-role-prod { background: var(--accent-soft); color: var(--accent); }
  tr.ci-runner-prod { background: var(--accent-soft); }
  .ci-pool-summary { font-size: 0.8rem; color: var(--muted); margin: 0.75rem 0 0; }
  .ci-util-building { font-size: 0.72rem; color: var(--muted); font-weight: 500; }`;

/**
 * @param {{ mac: object|null, vm: object|null }} hosts
 * @param {{ staleSecs: number, offlineSecs: number }} thresholds
 * @param {number} nowEpochSecs
 * @returns {string} full HTML document
 */
export function renderPage(hosts, thresholds, nowEpochSecs) {
  const bothEmpty = !hosts.mac && !hosts.vm;

  const body = bothEmpty
    ? '<p class="empty">no data from either host yet</p>'
    : `${renderHostSection("mac", hosts.mac, thresholds, nowEpochSecs)}${renderHostSection("vm", hosts.vm, thresholds, nowEpochSecs)}${renderGoalsSection(hosts, thresholds, nowEpochSecs)}${renderSentryCapSection(hosts)}${renderBacklogSection(hosts)}${renderGroupSections(hosts, nowEpochSecs)}`;

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="${PAGE_REFRESH_SECS}">
<title>Pipeline status</title>
<style>
${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 1.5rem;
    max-width: 72rem; background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 1.25rem; letter-spacing: -0.01em; }
  h2 { font-size: 0.95rem; font-weight: 600; margin: 0 0 0.75rem; }
  .badge { display: inline-flex; align-items: center; gap: 0.3em; padding: 0.15rem 0.6rem; border-radius: 0.375rem;
    font-weight: 600; font-size: 0.75rem; line-height: 1.4; }
  .badge.live { background: var(--green-soft); color: var(--green); }
  .badge.stale { background: var(--amber-soft); color: var(--amber); }
  .badge.offline { background: var(--red-soft); color: var(--red); }
  .badge.nodata { background: var(--gray-soft); color: var(--gray); }
  .badge.goal-running { background: var(--green-soft); color: var(--green); }
  .badge.goal-waiting_jp { background: var(--amber-soft); color: var(--amber); }
  .badge.goal-held { background: var(--red-soft); color: var(--red); }
  .badge.goal-between_cycles { background: var(--gray-soft); color: var(--gray); }
  .badge.goal-delivered { background: var(--green-soft); color: var(--green); }
  .badge.goal-stopped { background: var(--gray-soft); color: var(--gray); }
  .badge.slot-holds { background: var(--green-soft); color: var(--green); }
  .badge.slot-waits { background: var(--gray-soft); color: var(--muted); font-weight: 500; }
  .badge.slot-alongside { background: var(--gray-soft); color: var(--text); font-weight: 500; }
  .slot-icon { flex: none; vertical-align: -2px; }
  .slot-legend { display: flex; flex-wrap: wrap; gap: 0.35rem 1rem; margin: 0 0 0.6rem; font-size: 0.8rem; color: var(--muted); }
  .slot-key { display: inline-flex; align-items: center; gap: 0.3rem; }
  .host-down { margin-bottom: 1.25rem; padding: 1.5rem; border-radius: 0.75rem; background: #b91c1c; color: #ffffff; }
  .host-down h2 { font-size: 1.6rem; font-weight: 800; line-height: 1.2; margin: 0 0 0.5rem; }
  .host-down p { margin: 0.25rem 0 0; font-size: 1.05rem; }
  .host-down .host-down-action { font-size: 1.2rem; font-weight: 700; }
  .host-down-entry + .host-down-entry { margin-top: 1.25rem; padding-top: 1.25rem; border-top: 2px solid rgba(255, 255, 255, 0.5); }
  .alerts { margin-bottom: 1.25rem; padding: 1rem 1.25rem; border-radius: 0.75rem; background: var(--surface); border: 1px solid var(--amber); }
  .alerts h2 { color: var(--amber); margin-bottom: 0.6rem; }
  .alerts.alerts-red { border-color: var(--red); }
  .alerts.alerts-red h2 { color: var(--red); }
  .alerts ul { list-style: none; margin: 0; padding: 0; }
  .alerts li.alert { display: flex; flex-direction: column; gap: 0.2rem; padding: 0.6rem 0.8rem; margin-bottom: 0.5rem; border-radius: 0.5rem;
    border-left: 4px solid var(--amber); background: var(--amber-soft); font-size: 0.85rem; }
  .alerts li.alert:last-child { margin-bottom: 0; }
  .alerts li.alert-red { border-left-color: var(--red); background: var(--red-soft); }
  .alerts li.alert ul { list-style: disc; padding-left: 1.2rem; margin: 0.2rem 0; }
  .alerts li.alert li { font-size: 0.8rem; }
  .alert-hint { color: var(--muted); }
  .alerts-clear { margin: 0 0 1.25rem; font-size: 0.8rem; font-weight: 600; color: var(--green); }
  .backlog-help { font-size: 0.85rem; color: var(--muted); margin: 0 0 0.75rem; }
  .bp-controls { white-space: nowrap; text-align: center; }
  tr[draggable="true"] { cursor: grab; }
  tr[draggable="true"].bp-dragging { opacity: 0.4; cursor: grabbing; }
  .bp-handle { display: inline-block; padding: 0.15rem 0.4rem; border-radius: 0.3rem; color: var(--muted);
    font-size: 0.95rem; line-height: 1; cursor: grab; }
  .bp-handle:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .goals-closed h3 { font-size: 0.8rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 1.25em 0 0.5em; }
  .goals-closed ul { margin: 0; padding-left: 1.1em; font-size: 0.85rem; color: var(--muted); }
  a { color: var(--accent); }
  .table-scroll { overflow-x: auto; -webkit-overflow-scrolling: touch; }
  table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
  th { text-align: left; padding: 0.5rem 0.6rem; font-weight: 600; font-size: 0.75rem; text-transform: uppercase;
    letter-spacing: 0.03em; color: var(--muted); border-bottom: 1px solid var(--border); }
  td { text-align: left; padding: 0.55rem 0.6rem; border-bottom: 1px solid var(--border); }
  tbody tr:hover { background: var(--accent-soft); }
  tbody tr:last-child td { border-bottom: none; }
  section.host, section.group { margin-bottom: 1.25rem; padding: 1.1rem 1.25rem; border-radius: 0.75rem;
    background: var(--surface); border: 1px solid var(--border); }
${NAV_CSS}
  @media (max-width: 640px) {
    body { padding: 1rem; }
    section.host, section.group { padding: 0.9rem; }
    .table-scroll { overflow-x: visible; }
    table, tbody { display: block; width: 100%; }
    tr.cols { display: none; }
    tbody tr { display: block; border: 1px solid var(--border); border-radius: 0.5rem; margin-bottom: 0.6rem; overflow: hidden; }
    tbody tr:last-child { margin-bottom: 0; }
    tbody tr.subhead { border: none; border-radius: 0; margin: 0 0 0.4rem; }
    td { display: flex; justify-content: space-between; align-items: baseline; gap: 1rem; text-align: right; border-bottom: 1px solid var(--border); }
    tbody tr td:last-child { border-bottom: none; }
    td[data-label]::before { content: attr(data-label); font-weight: 600; font-size: 0.7rem; text-transform: uppercase;
      letter-spacing: 0.03em; color: var(--muted); text-align: left; flex-shrink: 0; }
    td[colspan] { display: block; text-align: left; font-weight: 600; border-bottom: none; padding: 0.3rem 0.1rem; }
  }
</style>
</head>
<body>
${renderNav("status")}
<h1>Pipeline status</h1>
${renderAlertsBanner(hosts, thresholds, nowEpochSecs)}${body}
</body>
</html>`;
}

// Issue #649: /ci tab's own self-contained style block, same pattern as PIPELINES_CSS/LEARNINGS_CSS
// below (each tab carries its own <style>, sharing only ROOT_VARS_CSS/NAV_CSS) — duplicates the
// badge/table rules `/`'s inline style also carries rather than touching that pinned block.
const CI_PAGE_CSS = `${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 1.5rem;
    max-width: 72rem; background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 1.25rem; letter-spacing: -0.01em; }
  h2 { font-size: 0.95rem; font-weight: 600; margin: 0 0 0.75rem; }
  a { color: var(--accent); }
  .empty { color: var(--muted); font-size: 0.9rem; }
  .badge { display: inline-flex; align-items: center; gap: 0.3em; padding: 0.15rem 0.6rem; border-radius: 0.375rem;
    font-weight: 600; font-size: 0.75rem; line-height: 1.4; }
  .badge.live { background: var(--green-soft); color: var(--green); }
  .badge.stale { background: var(--amber-soft); color: var(--amber); }
  .badge.offline { background: var(--red-soft); color: var(--red); }
  .badge.nodata { background: var(--gray-soft); color: var(--gray); }
  .table-scroll { overflow-x: auto; -webkit-overflow-scrolling: touch; }
  table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
  th { text-align: left; padding: 0.5rem 0.6rem; font-weight: 600; font-size: 0.75rem; text-transform: uppercase;
    letter-spacing: 0.03em; color: var(--muted); border-bottom: 1px solid var(--border); }
  td { text-align: left; padding: 0.55rem 0.6rem; border-bottom: 1px solid var(--border); }
  tbody tr:hover { background: var(--accent-soft); }
  tbody tr:last-child td { border-bottom: none; }
  section.group { margin-bottom: 1.25rem; padding: 1.1rem 1.25rem; border-radius: 0.75rem;
    background: var(--surface); border: 1px solid var(--border); }
${NAV_CSS}
${CI_QUEUE_CSS}
${CI_RUNNERS_CSS}
  @media (max-width: 640px) {
    body { padding: 1rem; }
    section.group { padding: 0.9rem; }
    .table-scroll { overflow-x: visible; }
    table, tbody { display: block; width: 100%; }
    tr.cols { display: none; }
    tbody tr { display: block; border: 1px solid var(--border); border-radius: 0.5rem; margin-bottom: 0.6rem; overflow: hidden; }
    tbody tr:last-child { margin-bottom: 0; }
    td { display: flex; justify-content: space-between; align-items: baseline; gap: 1rem; text-align: right; border-bottom: 1px solid var(--border); }
    tbody tr td:last-child { border-bottom: none; }
    td[data-label]::before { content: attr(data-label); font-weight: 600; font-size: 0.7rem; text-transform: uppercase;
      letter-spacing: 0.03em; color: var(--muted); text-align: left; flex-shrink: 0; }
  }`;

/**
 * CI tab (issue #649): the CI-queue panel (#644, moved off `/` — see renderPage above) plus the
 * per-runner table (#648's render consumer). Degrades gracefully: a neutral "no CI queue data
 * yet" line (nav still renders) when no host has ever sent `ci_queue` — never a render error.
 *
 * Issue #663 AC1: since `index.js`'s `handleBeat` now carries a host's last-known `ci_queue`
 * forward across beats that omit it, `pickFreshestCiQueue` effectively never returns null again
 * once ANY host has ever sent `ci_queue` — this "no CI queue data yet" branch now means exactly
 * that (truly never sent, not "the collector died"). A collector that stopped reporting is
 * instead surfaced by `renderCiQueuePanel`'s own offline-badge state (see
 * `renderCiQueueBadge`), reached through the non-null branch below.
 * @param {{ mac: object|null, vm: object|null }} hosts
 * @param {{ staleSecs: number, offlineSecs: number }} thresholds
 * @param {number} nowEpochSecs
 * @returns {string} full HTML document
 */
export function renderCiPage(hosts, thresholds, nowEpochSecs) {
  const picked = pickFreshestCiQueue(hosts);
  const body = !picked
    ? '<p class="empty">no CI queue data yet</p>'
    : `${renderCiQueuePanel(hosts, thresholds, nowEpochSecs)}${renderCiRunnersSection(picked.ciQueue.runners, picked.ciQueue.runners_total_sampled)}`;

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="${PAGE_REFRESH_SECS}">
<title>CI queue</title>
<style>
${CI_PAGE_CSS}
</style>
</head>
<body>
${renderNav("ci")}
<h1>CI queue</h1>
${body}
</body>
</html>`;
}

/**
 * Jobs tab (issue #756): the hosts' scheduled (cron) jobs, moved off `/` onto its own tab.
 * @param {{ mac: object|null, vm: object|null }} hosts
 * @returns {string} full HTML document
 */
export function renderJobsPage(hosts) {
  const body =
    renderCronSection(hosts) ||
    '<p class="empty">no scheduled-job data yet</p>';
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="${PAGE_REFRESH_SECS}">
<title>Scheduled jobs</title>
<style>
${CI_PAGE_CSS}
</style>
</head>
<body>
${renderNav("jobs")}
<h1>Scheduled jobs</h1>
${body}
</body>
</html>`;
}

// ---- Pending PRs tab: the last snapshot push-pending-prs.sh stored (src/pending-prs.js), grouped by repo.

const PR_CI_BADGES = {
  passing: ["live", "passing"],
  failing: ["offline", "failing"],
  pending: ["stale", "running"],
  none: ["nodata", "no checks"],
};
const PR_REVIEW_BADGES = {
  approved: ["live", "approved"],
  changes_requested: ["offline", "changes requested"],
  review_required: ["stale", "needs review"],
};

/** PR age: minutes under an hour, hours under two days, whole days after that. */
function formatPrAge(secs) {
  const mins = Math.max(0, Math.floor(secs / 60));
  if (mins < 60) return `${mins} min`;
  const hours = Math.floor(mins / 60);
  if (hours < 48) return `${hours} h`;
  return `${Math.floor(hours / 24)} d`;
}

function prCreatedMs(pr) {
  const ms = typeof pr.created_at === "string" ? Date.parse(pr.created_at) : NaN;
  return Number.isNaN(ms) ? null : ms;
}

/** Oldest first (the PR waiting longest leads); a PR without a creation time goes last. */
function sortPrsOldestFirst(prs) {
  return [...prs].sort((a, b) => {
    const am = prCreatedMs(a);
    const bm = prCreatedMs(b);
    if (am === null && bm === null) return 0;
    if (am === null) return 1;
    if (bm === null) return -1;
    return am - bm;
  });
}

function renderPrRow(pr, nowEpochSecs) {
  const label = pr.title ? `#${esc(pr.number)} ${esc(pr.title)}` : `#${esc(pr.number)}`;
  const link = isPrUrl(pr.url) ? `<a href="${esc(pr.url)}">${label}</a>` : label;
  const draft = pr.is_draft === true ? ' <span class="badge nodata">draft</span>' : "";
  const [ciClass, ciText] = PR_CI_BADGES[pr.ci_status] || PR_CI_BADGES.none;
  const review = PR_REVIEW_BADGES[pr.review_state];
  const reviewCell = review
    ? `<span class="badge ${review[0]}">${review[1]}</span>`
    : '<span class="muted">no review rule</span>';
  const createdMs = prCreatedMs(pr);
  const age = createdMs === null ? "" : formatPrAge(nowEpochSecs - Math.floor(createdMs / 1000));
  return `<tr class="pr-row"><td data-label="PR">${link}${draft}</td><td data-label="Author">${esc(pr.author)}</td><td data-label="CI"><span class="badge ${ciClass}">${ciText}</span></td><td data-label="Review">${reviewCell}</td><td data-label="Age">${age}</td></tr>`;
}

function renderPrRepoSection(entry, nowEpochSecs) {
  const prs = Array.isArray(entry.prs) ? entry.prs : [];
  const heading = `<a href="https://github.com/${esc(entry.repo)}/pulls">${esc(entry.repo)}</a> <span class="count">${prs.length}</span>`;
  const body =
    prs.length === 0
      ? '<p class="empty">No open PRs.</p>'
      : `<div class="table-scroll"><table>
      <thead><tr class="cols"><th>PR</th><th>Author</th><th>CI</th><th>Review</th><th>Age</th></tr></thead>
      <tbody>${sortPrsOldestFirst(prs).map((pr) => renderPrRow(pr, nowEpochSecs)).join("")}</tbody>
    </table></div>`;
  return `<section class="group prs-repo">
    <h2>${heading}</h2>
    ${body}
  </section>`;
}

function renderPrSummary(record, nowEpochSecs) {
  const repoCount = record.repos.length;
  const prCount = record.repos.reduce((n, r) => n + (Array.isArray(r.prs) ? r.prs.length : 0), 0);
  const updated = formatCet(record.received_at);
  const receivedMs = typeof record.received_at === "string" ? Date.parse(record.received_at) : NaN;
  const stale =
    Number.isNaN(receivedMs) || nowEpochSecs - Math.floor(receivedMs / 1000) >= PENDING_PRS_STALE_SECS;
  const summary = `<p class="prs-summary">${prCount} open PR${prCount === 1 ? "" : "s"} across ${repoCount} repo${repoCount === 1 ? "" : "s"}${updated ? ` · updated ${updated} CET` : ""}</p>`;
  const staleNote = stale
    ? `<p class="prs-stale"><span class="badge stale">stale</span> No update for over ${PENDING_PRS_STALE_SECS / 3600} h: the collector may be down.</p>`
    : "";
  return `${summary}${staleNote}`;
}

const PENDING_PRS_CSS = `  .prs-summary { font-size: 0.9rem; color: var(--muted); margin: -0.5rem 0 1rem; }
  .prs-stale { font-size: 0.85rem; color: var(--muted); margin: 0 0 1rem; }
  section.prs-repo h2 { display: flex; align-items: center; gap: 0.5rem; }
  section.prs-repo h2 .count { font-size: 0.75rem; font-weight: 600; color: var(--muted); }
  .muted { color: var(--muted); font-size: 0.8rem; }`;

/**
 * Pending PRs tab: the open PRs across JP's repos from the last pushed snapshot (POST /prs/push),
 * one section per repo. `record` is loadPendingPrsRecord's result (null before the first push).
 * @param {({generated_at: string, repos: object[], received_at: string|null}) | null} record
 * @param {number} nowEpochSecs
 * @returns {string} full HTML document
 */
export function renderPendingPrsPage(record, nowEpochSecs) {
  let body;
  if (!record || !Array.isArray(record.repos)) {
    body =
      '<p class="empty">No pending-PR snapshot yet. The collector (skills/orchestrate/push-pending-prs.sh) fills this tab a few times a day.</p>';
  } else if (record.repos.length === 0) {
    body = `${renderPrSummary(record, nowEpochSecs)}<p class="empty">The last snapshot listed no repos.</p>`;
  } else {
    body = `${renderPrSummary(record, nowEpochSecs)}${record.repos.map((r) => renderPrRepoSection(r, nowEpochSecs)).join("\n")}`;
  }
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="${PAGE_REFRESH_SECS}">
<title>Pending PRs</title>
<style>
${CI_PAGE_CSS}
${PENDING_PRS_CSS}
</style>
</head>
<body>
${renderNav("prs")}
<h1>Pending PRs</h1>
${body}
</body>
</html>`;
}

const PIPELINES_CSS = `${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 1.5rem; max-width: 72rem; overflow-wrap: anywhere;
    background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 1.25rem; letter-spacing: -0.01em; }
  h2 { font-size: 0.95rem; font-weight: 600; margin: 0 0 0.75rem; }
  a { color: var(--accent); }
${NAV_CSS}
  section.group { margin-bottom: 1.25rem; padding: 1.1rem 1.25rem; border-radius: 0.75rem;
    background: var(--surface); border: 1px solid var(--border); }
  .intake-docs h3 { font-size: 0.85rem; font-weight: 600; margin: 0.9rem 0 0.35rem; }
  .intake-docs h3:first-child { margin-top: 0; }
  .intake-docs p { margin: 0 0 0.5rem; font-size: 0.85rem; color: var(--text); line-height: 1.5; }
  .intake-docs ul { margin: 0 0 0.5rem; padding-left: 1.3rem; font-size: 0.85rem; color: var(--text); line-height: 1.5; }
  .intake-docs code { background: var(--bg); border: 1px solid var(--border); border-radius: 0.25rem; padding: 0.05rem 0.3rem; font-size: 0.82em; }
  .intake-docs li strong { color: var(--accent); }
  .legend h3 { font-size: 0.8rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 1em 0 0.5em; }
  .legend dt { font-weight: 600; margin-top: 0.6em; font-size: 0.85rem; }
  .legend dd { margin: 0.1em 0 0 0; color: var(--muted); font-size: 0.85rem; }
  .story p { margin: 0 0 0.6rem; font-size: 0.88rem; color: var(--text); line-height: 1.55; }
  .story ol { margin: 0 0 0.5rem; padding-left: 1.4rem; font-size: 0.85rem; color: var(--text); line-height: 1.6; }
  .story li { margin-bottom: 0.3rem; }
  .category { margin: 1.75rem 0 0.75rem; }
  .category:first-of-type { margin-top: 1.25rem; }
  .category-title { font-size: 1.05rem; font-weight: 700; margin: 0 0 0.2rem; letter-spacing: -0.01em; }
  .category-note { font-size: 0.85rem; color: var(--muted); margin: 0 0 0.9rem; line-height: 1.5; }
  .track-summary { font-size: 0.82rem; color: var(--muted); margin: -0.35rem 0 0.75rem; line-height: 1.45; }
  .uml-scroll { overflow-x: auto; max-width: 100%; padding-bottom: 0.3rem; }
  .uml { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: row; align-items: stretch; gap: 0; width: max-content; }
  .uml li { max-width: 18rem; display: flex; align-items: center; }
  .uml .link { display: flex; align-items: center; justify-content: center; width: 1.8rem; flex: 0 0 auto;
    color: var(--muted); font-size: 1.1rem; align-self: center; }
  .uml .node { border: 1px solid var(--border); border-radius: 0.5rem; max-width: 18rem; box-sizing: border-box; overflow: hidden; }
  .uml .node b { display: block; padding: 0.4rem 0.7rem; font-size: 0.85rem; font-weight: 600;
    background: var(--bg); border-bottom: 1px solid var(--border); }
  .uml .node .chip { display: inline-block; margin: 0.45rem 0.7rem 0; padding: 0.15rem 0.5rem; border-radius: 0.375rem;
    font-size: 0.72rem; font-weight: 600; background: var(--accent-soft); color: var(--accent); }
  .uml .node .chip[data-soon] { background: var(--amber-soft); color: var(--amber); }
  .uml .node ul { margin: 0; padding: 0.4rem 0.7rem 0.4rem 1.7rem; font-size: 0.8rem; color: var(--muted); }
  @media (max-width: 640px) {
    .uml { flex-direction: column; width: 100%; }
    .uml li { max-width: 100%; }
    .uml .node { max-width: 100%; }
    .uml .link { width: auto; height: 1.4rem; transform: rotate(90deg); }
  }`;

/** UML-style box: stage name, the GitHub marker/label that routes into it (if any), and what it reads. */
function renderNode(stage) {
  const when = stage.when;
  const chip = when
    ? `<span class="chip"${when.coming ? ' data-soon="1"' : ""}>${esc(when.label)}${when.coming ? " (coming)" : ""}</span>`
    : "";
  const inputs = (stage.inputs || []).map((x) => `<li>${esc(x)}</li>`).join("");
  return `<div class="node"><b>${esc(stage.name)}</b>${chip}<ul>${inputs}</ul></div>`;
}

function renderTrack(track) {
  const items = track.stages
    .map((stage, i) => {
      const link =
        i > 0 ? '<span class="link" aria-hidden="true">&rarr;</span>' : "";
      return `<li>${link}${renderNode(stage)}</li>`;
    })
    .join("");
  const summary = track.summary
    ? `<p class="track-summary">${esc(track.summary)}</p>`
    : "";
  const id = track.id ? ` id="track-${esc(track.id)}"` : "";
  return `<section class="group"${id}><h2>${esc(track.title)}</h2>${summary}<div class="uml-scroll"><ol class="uml">${items}</ol></div></section>`;
}

/** Plain-language top-to-bottom narration: where a ticket starts, how it gets classified, which lane
 * that puts it in, and how it ships. Not drift-checked — scene-setting prose, not a stage list. */
function renderStory() {
  return `<section class="group story">
    <h2>The story: how a ticket gets from "reported" to "shipped"</h2>
    <p>Every ticket starts at one of five places, gets classified by either the <code>intake</code> agent or <code>product-manager</code>, lands in one of the lanes further down this page, and ships through the same release step at the end. In plain terms, step by step:</p>
    <ol>
      <li><strong>It starts somewhere.</strong> JP tells a session about a bug or idea directly; staff submit it through the in-app feedback form; Sentry's poller files it from a production error; the hourly backlog scan notices an issue nobody filed through those first two; or <code>pipeline-adjudicator</code> files its own self-heal fix ticket after a confirmed pipeline incident.</li>
      <li><strong>Someone classifies it.</strong> The feedback-form and Sentry paths go through the <code>intake</code> agent first, which reads it, decides bug vs. idea vs. duplicate vs. noise, and applies labels. Every other path — JP direct, the backlog scan, the adjudicator's own ticket — skips intake entirely and goes straight to <code>product-manager</code>, which classifies and labels it the same way intake would have.</li>
      <li><strong>Labels decide the lane.</strong> See "What intake decides, and where it lands" just below for the exact mapping. In short: a clear bug usually ends up in the Fast lane; anything bigger, unclear, or needing a spec goes through product-manager's own full review before a lane is picked.</li>
      <li><strong>The lane does the work.</strong> The full lane adds design and architecture gates where a ticket needs them, then locks in tests before the developer builds; the fast lane skips those gates and the developer works as a single loop: regression test first, run the checks, self-review, then open the PR. Both end in a code review.</li>
      <li><strong>It ships.</strong> Every lane finishes at the same release step: the deployer merges once both reviewers pass, and a risky-list change (one the app repo's <code>.github/release-routing.txt</code> routes to staging) still waits on JP's own go-ahead — everything else goes out on its own.</li>
    </ol>
  </section>`;
}

/** Static documentation: how intake and product-manager classify a ticket, what each outcome is
 * called, and which track below it lands in. Not drift-checked — these mechanisms live in
 * supervisor.sh/agents, not in a PIPELINES stage list. */
function renderIntakeDocs() {
  return `<section class="group intake-docs">
    <h2>How tickets get picked up</h2>
    <h3><code>intake</code> is a classifier, not a lane — it runs before a ticket ever reaches one</h3>
    <p>The <code>intake</code> agent only ever triages one kind of raw input: a staff-feedback-form submission, or a Sentry-filed issue. It never appears as a stage in any track below — its whole job is to read that raw report, decide bug vs. idea vs. duplicate vs. noise, and attach the labels that route the ticket into <code>product-manager</code> and from there into a lane. A ticket JP reports directly, or that the backlog scan surfaces, never passes through intake at all: <code>product-manager</code> classifies and labels those itself.</p>
    <h3>What intake decides, and where it lands</h3>
    <ul>
      <li><strong>Feedback-form bug</strong> &rarr; intake labels it <code>bug</code> + <code>fast-lane</code> (a hint, not a guarantee) + <code>user-feedback</code>. <code>product-manager</code> then usually honours that hint and sends it into the <a href="#track-fast">Fast lane</a> — unless the fix needs a schema change or a new endpoint, which forces the <a href="#track-lane-rule">Lane rule</a> to pick the full lane instead.</li>
      <li><strong>Feedback-form idea, unclear report, or one missing required info</strong> &rarr; intake labels it <code>user-feedback-needs-spec</code>. A product-manager-only run writes the spec; it is not in any lane yet — it only enters one once that spec is approved and labelled into a lane.</li>
      <li><strong>Sentry-filed bug</strong> &rarr; intake labels it <code>bug</code> + <code>user-feedback</code>, never <code>fast-lane</code>. It waits for JP's go-ahead (or an auto-go setting), then <code>product-manager</code> picks the <a href="#track-code">full</a> or <a href="#track-fast">fast</a> lane itself, the same way it would for any other ticket.</li>
      <li><strong>Sentry noise, or a duplicate intake matches to an existing ticket</strong> &rarr; closed immediately by intake. It never reaches a lane.</li>
      <li><strong>JP reports a bug or idea directly to a session, or the hourly backlog scan surfaces one</strong> &rarr; no <code>intake</code> agent involved at all. <code>product-manager</code> classifies and labels it the same way, then routes it into a lane exactly as above.</li>
      <li><strong>A self-heal fix ticket from <code>pipeline-adjudicator</code></strong> &rarr; the adjudicator labels and queues its own ticket, bypassing intake (and the usual goal wait) the same way a direct JP report does.</li>
    </ul>
    <h3>Where the <code>user-feedback</code> label matters</h3>
    <p>The supervisor's dispatch loop normally only starts a ticket's own goal. <code>user-feedback</code> is the one exception: a ticket carrying that label is auto-dispatched even with no goal covering it. Everything else with just <code>agent-go</code> and no goal sits unclaimed until someone registers a goal for it.</p>
    <h3>What a "goal" is</h3>
    <p>A goal only exists if someone explicitly registers one with <code>deliver.sh</code> (a milestone, a single issue, "all milestones", or the standing staff-feedback goal). Goals are never created automatically.</p>
    <h3>How a ticket joins a goal</h3>
    <p>Automatically, once a goal that covers it has been registered: a milestone goal covers every ticket in that milestone, a single-issue goal covers just that issue, and the standing feedback goal covers every open <code>user-feedback</code> ticket that no other goal covers. Stopping a goal does not hand its tickets to the feedback goal: they wait until JP releases them (<code>deliver.sh release</code>). A ticket in an unregistered milestone is covered by nothing.</p>
  </section>`;
}

/** Plain-language heading + one-line note shown above each group of tracks (render-only; a track
 * with no `group`, or an unrecognised one, is rendered after these with no heading of its own). */
const TRACK_GROUPS = [
  {
    key: "main",
    heading: "The normal path for most tickets",
    note: "Every ordinary ticket moves through one of these — a fuller build with review gates, or a quick fix that skips them — and the rule below decides which.",
  },
  {
    key: "special",
    heading: "Special cases — only some tickets hit these",
    note: "Infrastructure changes, pipeline incidents, an unattended multi-ticket lead, and the shared release step every lane ends at.",
  },
];

/** Groups tracks by `group` (preserving each group's relative order), then renders a heading +
 * note per known group, falling back to an unheaded run for anything ungrouped. */
function renderGroupedTracks(data) {
  const byGroup = new Map(TRACK_GROUPS.map((g) => [g.key, []]));
  const rest = [];
  for (const track of data) {
    const bucket = byGroup.get(track.group);
    if (bucket) bucket.push(track);
    else rest.push(track);
  }
  const groups = TRACK_GROUPS.map((g) => {
    const tracks = byGroup.get(g.key);
    if (tracks.length === 0) return "";
    return `<div class="category"><h2 class="category-title">${esc(g.heading)}</h2><p class="category-note">${esc(g.note)}</p>${tracks.map(renderTrack).join("")}</div>`;
  }).join("");
  return `${groups}${rest.map(renderTrack).join("")}`;
}

/**
 * Pipelines tab: one UML-style diagram per lane (stage, routing marker/label, inputs), server-rendered, no JS.
 * @param {Array<object>} [data]
 * @returns {string} full HTML document
 */
export function renderPipelines(data = PIPELINES) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Pipelines</title>
<style>
${PIPELINES_CSS}
</style>
</head>
<body>
${renderNav("pipelines")}
<h1>How tickets are routed</h1>
${renderStory()}
${renderIntakeDocs()}
${renderGroupedTracks(data)}
${renderLegend()}
</body>
</html>`;
}

/**
 * References tab (issue #887): a static list of links. No JS, no KV access; reuses the Pipelines styles.
 * @returns {string} full HTML document
 */
export function renderReferencesPage() {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>References</title>
<style>
${PIPELINES_CSS}
</style>
</head>
<body>
${renderNav("references")}
<h1>References</h1>
<section class="group">
  <ul>
    <li><a href="https://claude.ai/artifact/7nbu818YR4HuTiHuXXHyvK" target="_blank" rel="noopener noreferrer">Pipeline Tick Flow</a></li>
  </ul>
</section>
</body>
</html>`;
}

const LEARNINGS_CSS = `${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 1.5rem; max-width: 72rem;
    background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 1.25rem; letter-spacing: -0.01em; }
  a { color: var(--accent); }
${NAV_CSS}
  .learnings-help { font-size: 0.85rem; color: var(--muted); margin: 0 0 1.25rem; line-height: 1.5; max-width: 48rem; }
  .learnings-list { list-style: none; margin: 0; padding: 0; }
  .learning-row { display: flex; gap: 0.75rem; align-items: flex-start; padding: 0.85rem 0;
    border-bottom: 1px solid var(--border); }
  .learning-row:last-child { border-bottom: none; }
  .learning-edit { flex: 1; display: flex; flex-direction: column; gap: 0.35rem; }
  .learning-edit textarea { width: 100%; min-height: 3.2rem; font-family: inherit; font-size: 0.85rem;
    padding: 0.5rem 0.6rem; border-radius: 0.4rem; border: 1px solid var(--border); background: var(--bg);
    color: var(--text); resize: vertical; box-sizing: border-box; }
  .learning-meta { font-size: 0.72rem; color: var(--muted); }
  .learning-actions { display: flex; flex-direction: column; gap: 0.4rem; flex: 0 0 auto; }
  .learning-row button { font-size: 0.78rem; padding: 0.4rem 0.7rem; border-radius: 0.4rem;
    border: 1px solid var(--border); background: var(--surface); color: var(--text); cursor: pointer; }
  .learning-row button:hover { background: var(--accent-soft); }
  .empty { color: var(--muted); font-size: 0.9rem; }`;

/** One entry: an edit form (textarea + Save) and a separate delete form (Delete) — two plain
 * HTML forms, no JS, each posting straight to /learnings/edit or /learnings/delete. */
function renderLearningRow(entry) {
  return `<li class="learning-row">
    <form method="POST" action="/learnings/edit" class="learning-edit">
      <input type="hidden" name="id" value="${esc(entry.id)}">
      <textarea name="text" rows="2">${esc(entry.text)}</textarea>
      <div class="learning-meta">added ${esc(entry.added_at)}</div>
      <button type="submit">Save</button>
    </form>
    <form method="POST" action="/learnings/delete" class="learning-actions">
      <input type="hidden" name="id" value="${esc(entry.id)}">
      <button type="submit">Delete</button>
    </form>
  </li>`;
}

/**
 * Learnings tab: the message-triage agent's running "learnings" log, pushed one-way from JP's
 * Mac (POST /learnings/push). Editing or deleting a row only changes what this page shows —
 * the Worker can't reach JP's Mac to update the real file, so the agent still reads its own copy
 * until that's fixed there too.
 * @param {Array<{id: string, text: string, added_at: string}>} entries
 * @returns {string} full HTML document
 */
export function renderLearnings(entries) {
  const list = entries.length
    ? `<ul class="learnings-list">${entries.map(renderLearningRow).join("")}</ul>`
    : '<p class="empty">no learnings pushed yet</p>';
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Learnings</title>
<style>
${LEARNINGS_CSS}
</style>
</head>
<body>
${renderNav("learnings")}
<h1>Message-triage learnings</h1>
<p class="learnings-help">Pushed one-way from message-triage's running learnings log on JP's Mac. Editing or
  deleting a row here only changes what this page shows — the agent still reads its own file, so a lesson
  removed here should also be removed there once it's actually been acted on.</p>
${list}
</body>
</html>`;
}

const PUBLISHING_CSS = `${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 1rem; max-width: 72rem; overflow-wrap: anywhere;
    background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 0.6rem; letter-spacing: -0.01em; }
  h2 { font-size: 0.95rem; font-weight: 600; margin: 0 0 0.75rem; }
  h3 { font-size: 0.85rem; font-weight: 600; margin: 0.9rem 0 0.35rem; }
  h3:first-child { margin-top: 0; }
  a { color: var(--accent); }
${NAV_CSS}
  section.group { margin-bottom: 1rem; padding: 1rem; border-radius: 0.75rem;
    background: var(--surface); border: 1px solid var(--border); }
  .publishing-lede { font-size: 0.85rem; color: var(--muted); margin: 0 0 1rem; line-height: 1.5; }
  .publishing-flow { list-style: none; margin: 0; padding: 0; display: flex; flex-wrap: wrap; align-items: stretch; gap: 0.4rem; }
  .publishing-flow .arrow { align-self: center; color: var(--muted); font-size: 1.1rem; }
  .stage { flex: 1 1 8.5rem; min-width: 0; display: flex; flex-direction: column; gap: 0.3rem;
    border: 1px solid var(--border); border-radius: 0.5rem; background: var(--bg); padding: 0.6rem 0.7rem; }
  .stage b { font-size: 0.85rem; font-weight: 600; }
  .stage-meta { font-size: 0.75rem; color: var(--muted); }
  .stage-note { font-size: 0.75rem; color: var(--muted); line-height: 1.4; }
  .pill { display: inline-block; align-self: flex-start; font-size: 0.7rem; font-weight: 600; padding: 0.12rem 0.45rem; border-radius: 0.375rem;
    background: var(--gray-soft); color: var(--gray); }
  .pill[data-status="ok"] { background: var(--green-soft); color: var(--green); }
  .pill[data-status="waiting"] { background: var(--amber-soft); color: var(--amber); }
  .pill[data-status="blocked"] { background: var(--red-soft); color: var(--red); }
  .table-scroll { overflow-x: auto; max-width: 100%; }
  table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
  th, td { text-align: left; vertical-align: top; padding: 0.5rem 0.6rem; border-bottom: 1px solid var(--border); }
  th { font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); font-weight: 600; }
  .platform-note { font-size: 0.75rem; color: var(--muted); margin-top: 0.3rem; }
  .publishing-docs p, .publishing-docs li { font-size: 0.85rem; line-height: 1.55; }
  .publishing-docs p { margin: 0 0 0.5rem; }
  .publishing-docs ul { margin: 0 0 0.5rem; padding-left: 1.3rem; }
  .publishing-docs code { background: var(--bg); border: 1px solid var(--border); border-radius: 0.25rem; padding: 0.05rem 0.3rem; font-size: 0.82em; }
  .empty { color: var(--muted); font-size: 0.9rem; margin: 0; line-height: 1.5; }
  @media (max-width: 640px) {
    .publishing-flow { flex-direction: column; flex-wrap: nowrap; }
    .publishing-flow .arrow { align-self: center; transform: rotate(90deg); }
    .stage { flex: 0 0 auto; width: 100%; }
    table, thead, tbody, tr, td { display: block; width: 100%; }
    thead { display: none; }
    tr { border-bottom: 1px solid var(--border); padding: 0.35rem 0; }
    td { border-bottom: none; padding: 0.2rem 0.1rem; }
    td::before { content: attr(data-label); display: block; font-size: 0.7rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); }
  }`;

const PUBLISHING_STAGE_LABELS = {
  ok: "Done",
  waiting: "Waiting",
  blocked: "Blocked",
  not_tracked: "Not tracked yet",
};

const PUBLISHING_PLATFORM_LABELS = {
  ok: "Connected",
  none: "Nothing sent",
  skipped: "Skipped",
  disconnected: "Disconnected",
};

// Platform state -> the pill colour reused from the stage pills (data-status values).
const PUBLISHING_PLATFORM_PILL = {
  ok: "ok",
  none: "not_tracked",
  skipped: "waiting",
  disconnected: "blocked",
};

function renderPublishingStage(stage) {
  const count = `${esc(stage.count)} ${stage.count === 1 ? "item" : "items"}`;
  const when = stage.last_at ? formatCet(stage.last_at) : "no date yet";
  const note = stage.note ? `<span class="stage-note">${esc(stage.note)}</span>` : "";
  return `<li class="stage"><b>${esc(stage.name)}</b><span class="pill" data-status="${esc(stage.status)}">${esc(PUBLISHING_STAGE_LABELS[stage.status])}</span><span class="stage-meta">${count} &middot; ${esc(when)}</span>${note}</li>`;
}

function renderPublishingPlatformRow(platform) {
  const over =
    platform.sent_today > platform.daily_cap
      ? ` <span class="pill" data-status="blocked">over cap</span>`
      : "";
  const last = platform.last_send_at ? formatCet(platform.last_send_at) : "never";
  const note = platform.note ? `<div class="platform-note">${esc(platform.note)}</div>` : "";
  return `<tr><td data-label="Platform">${esc(platform.channel)}</td><td data-label="Sent today">${esc(platform.sent_today)} of ${esc(platform.daily_cap)}${over}</td><td data-label="Last send">${esc(last)}</td><td data-label="State"><span class="pill" data-status="${esc(PUBLISHING_PLATFORM_PILL[platform.state])}">${esc(PUBLISHING_PLATFORM_LABELS[platform.state])}</span>${note}</td></tr>`;
}

/** Stage flow (top to bottom on a phone, left to right wider), with an arrow between stages. */
function renderPublishingFlow(stages) {
  return `<ol class="publishing-flow">${stages
    .map((stage, i) => {
      const arrow = i > 0 ? '<li class="arrow" aria-hidden="true">&rarr;</li>' : "";
      return `${arrow}${renderPublishingStage(stage)}`;
    })
    .join("")}</ol>`;
}

function renderPublishingPlatforms(platforms) {
  if (platforms.length === 0) return '<p class="empty">No platforms reported.</p>';
  return `<div class="table-scroll"><table>
      <thead><tr><th>Platform</th><th>Sent today</th><th>Last send</th><th>State</th></tr></thead>
      <tbody>${platforms.map(renderPublishingPlatformRow).join("")}</tbody>
    </table></div>`;
}

/** Static, plain-language documentation of the pipeline. Not drawn from the snapshot. */
function renderPublishingDocs() {
  return `<section class="group publishing-docs">
    <h2>How the publishing pipeline works</h2>
    <p>Each blog post goes from a seed idea to a live article, then to a short run of social posts. Nothing runs on a schedule yet: a run is started by hand.</p>
    <h3>The stages</h3>
    <ul>
      <li><strong>Ideas and research.</strong> JP picks seed rows in the SEO tab of the Google Ads sheet. Each article gets a candidates file in its state folder.</li>
      <li><strong>Draft.</strong> The blog-writer agent drafts about 600 words from the seed and writes it to a branch. It never publishes.</li>
      <li><strong>SEO and AEO check.</strong> The blog-publisher agent checks the title, the keyword, and that the direct answer comes first. A script also checks length, banned phrases and word count. Not reported on this page yet.</li>
      <li><strong>Hero image.</strong> The picker chooses a real photo from the Drive library, never stock, logos or people, and resizes it. One photo can be the hero of at most one post per calendar quarter. No approval step.</li>
      <li><strong>Website PR and publish.</strong> The blog-publisher commits to a branch, opens a pull request on the website repo, waits for CI, merges, and checks the live URL. Not reported on this page yet.</li>
      <li><strong>Buffer queue.</strong> The queue script turns each social post into a Buffer payload with UTM-tagged links. It is a dry run unless sent with an explicit flag.</li>
      <li><strong>Social posts.</strong> Four to six standalone posts per article, one per section. Each quotes a span from the article, and the check rejects any post whose quote does not match.</li>
    </ul>
    <h3>Where state lives</h3>
    <ul>
      <li>Per article: <code>pipeline/state/&lt;article&gt;/</code> in the content engine repo. Files include <code>candidates.json</code>, <code>drafts.json</code>, <code>hero.jpg</code>, <code>social.json</code>, <code>buffer-dry-run.json</code> (what would be sent) and <code>buffer-sent.json</code> (what Buffer accepted).</li>
      <li>Hero reuse: <code>pipeline/state/hero_ledger.json</code>.</li>
      <li>The Buffer queue itself lives in Buffer. Its token is kept in the Mac keychain, never in the repo.</li>
      <li>This page shows the last snapshot pushed from the Mac, not live state. Its "as of" time is when that snapshot was built.</li>
    </ul>
    <h3>The daily cap</h3>
    <p>At most one post per platform (LinkedIn, Facebook, Instagram) per Toronto calendar day. The queue script skips a post when its platform already has a successful send that day, or an earlier post in the same batch lands on that day. "Sent today" counts successful sends against that cap, and "over cap" means more sends landed that day than the cap allows.</p>
    <p>"Last send" is the time Buffer gave the post, which for a queued post is its slot in the queue.</p>
    <h3>What needs JP's approval</h3>
    <ul>
      <li><strong>Starting a run.</strong> Today JP asks for it, or a session runs the writer and publisher steps.</li>
      <li><strong>Sending social posts live.</strong> The queue is a dry run unless sent with the send flag, and publishing immediately needs a second explicit confirmation. Live sending needs JP's go.</li>
      <li><strong>Instagram.</strong> It needs an image or video attached, and it stays disconnected in Buffer until it is reconnected.</li>
    </ul>
  </section>`;
}

/**
 * Publishing tab: the pipeline's stages (flow), today's sends per platform against the daily cap,
 * and plain-language docs. `record` is the stored snapshot (see src/publishing.js) or null before any
 * push. Server-rendered, no JS, every value through esc().
 * @param {(ReturnType<typeof loadPublishingRecord>) | null} record
 * @returns {string} full HTML document
 */
export function renderPublishingPage(record) {
  const body = record
    ? `<p class="publishing-lede">Snapshot built ${esc(formatCet(record.generated_at))} CET${record.received_at ? `, received ${esc(formatCet(record.received_at))} CET` : ""}.</p>
    <section class="group"><h2>Pipeline status</h2>${renderPublishingFlow(record.stages)}</section>
    <section class="group"><h2>Per platform, today</h2>${renderPublishingPlatforms(record.platforms)}</section>`
    : `<section class="group"><p class="empty">No publishing snapshot has been pushed yet. The Mac sends one with pipeline/publishing_status_push.py in the content engine repo; until then the stage and platform status is empty.</p></section>`;
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Publishing</title>
<style>
${PUBLISHING_CSS}
</style>
</head>
<body>
${renderNav("publishing")}
<h1>Publishing</h1>
${body}
${renderPublishingDocs()}
</body>
</html>`;
}

const INSIGHTS_CSS = `${ROOT_VARS_CSS}
  body { font-family: system-ui, -apple-system, sans-serif; color: var(--text); background: var(--bg);
    margin: 0 auto; padding: 1rem; max-width: 46rem; line-height: 1.45; overflow-wrap: anywhere; }
  nav { display: flex; flex-wrap: wrap; gap: 0.6rem 0.9rem; font-size: 0.9rem; margin-bottom: 1rem; }
  nav a { color: var(--muted); text-decoration: none; }
  nav a[aria-current="page"] { color: var(--text); font-weight: 600; }
  h1 { font-size: 1.4rem; margin: 0.5rem 0; }
  .insights-lede { color: var(--muted); font-size: 0.9rem; }
  .insight { border: 1px solid var(--border); border-radius: 0.6rem; padding: 0.9rem 1rem; margin: 0.9rem 0;
    background: var(--surface); }
  .insight h2 { font-size: 1.05rem; margin: 0 0 0.35rem; }
  .insight-meta { color: var(--muted); font-size: 0.8rem; margin: 0 0 0.6rem; }
  .insight-body { white-space: pre-wrap; font-size: 0.92rem; margin: 0; }
  .insight-citations { font-size: 0.85rem; margin: 0.7rem 0 0; padding-left: 1.2rem; }
  .insight-citations a { color: var(--text); }
  .empty { color: var(--muted); font-size: 0.9rem; }`;

const INSIGHT_KIND_LABELS = { internal: "Internal", public_page: "Public page" };
const INSIGHT_STATUS_LABELS = {
  draft: "Draft",
  qa_failed: "QA failed",
  needs_review: "Needs review",
  approved: "Approved",
  published: "Published",
};

/** One citation: an http(s) URL becomes a link, anything else (or no URL) is plain text. */
function renderInsightCitation(citation) {
  const label = citation.title || citation.url || "";
  if (isSafeCitationUrl(citation.url)) {
    return `<li><a href="${esc(citation.url)}" target="_blank" rel="noopener noreferrer">${esc(label)}</a></li>`;
  }
  return `<li>${esc(label)}</li>`;
}

function renderInsightItem(item) {
  const created = item.created_at ? `created ${formatCet(item.created_at)} CET` : "no date";
  const citations = item.citations.length
    ? `<ul class="insight-citations">${item.citations.map(renderInsightCitation).join("")}</ul>`
    : "";
  return `<article class="insight">
    <h2>${esc(item.title)}</h2>
    <p class="insight-meta">${esc(INSIGHT_KIND_LABELS[item.kind] ?? item.kind)} &middot; ${esc(INSIGHT_STATUS_LABELS[item.status] ?? item.status)} &middot; ${esc(created)}</p>
    ${item.body_md ? `<div class="insight-body">${esc(item.body_md)}</div>` : ""}
    ${citations}
  </article>`;
}

/**
 * Insights tab: the content engine's generated insights (content_items), pushed one-way from the
 * Mac (POST /insights/push, skills/orchestrate/push-insights.sh). Read-only: nothing on this page
 * writes back. `record` is the stored snapshot (see src/insights.js) or null before any push.
 * Server-rendered, no JS, every value through esc().
 * @param {(ReturnType<typeof loadInsightsRecord>) | null} record
 * @returns {string} full HTML document
 */
export function renderInsightsPage(record) {
  const items = record ? record.items : [];
  const lede = record && record.received_at
    ? `<p class="insights-lede">Generated insights from the content engine database. Last change received ${esc(formatCet(record.received_at))} CET.</p>`
    : `<p class="insights-lede">Generated insights from the content engine database.</p>`;
  const body = items.length
    ? items.map(renderInsightItem).join("")
    : `<p class="empty">No insights have been generated yet. The content engine has not written any; this page shows them once they are pushed.</p>`;
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Insights</title>
<style>
${INSIGHTS_CSS}
</style>
</head>
<body>
${renderNav("insights")}
<h1>Insights</h1>
${lede}
${body}
</body>
</html>
`;
}
