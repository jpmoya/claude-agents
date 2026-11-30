// src/insight-queue-render.js — the Insights queue tab (GET /insights/queue). Server-rendered, no JS:
// every decision is a plain POST form to /insights/queue/decide (303 back here). Every value goes
// through esc(). Layout is one column with a 16px gutter and wrapping buttons, so nothing scrolls
// sideways on a phone.

import { esc, renderNav, ROOT_VARS_CSS, NAV_CSS } from "./render.js";

const QUEUE_CSS = `${ROOT_VARS_CSS}
  body { font-family: -apple-system, "Inter", "Segoe UI", system-ui, sans-serif; margin: 0; padding: 16px;
    max-width: 72rem; overflow-wrap: anywhere; background: var(--bg); color: var(--text); -webkit-font-smoothing: antialiased; }
  h1 { font-size: 1.3rem; font-weight: 700; margin: 0 0 0.6rem; letter-spacing: -0.01em; }
  h2 { font-size: 0.95rem; font-weight: 600; margin: 0 0 0.75rem; }
  a { color: var(--accent); }
${NAV_CSS}
  section.group { margin-bottom: 1rem; padding: 1rem; border-radius: 0.75rem; min-width: 0;
    background: var(--surface); border: 1px solid var(--border); }
  .queue-lede { font-size: 0.85rem; color: var(--muted); margin: 0 0 1rem; line-height: 1.5; }
  .queue-card { min-width: 0; padding: 0.75rem 0; border-top: 1px solid var(--border); }
  .queue-card:first-child { border-top: none; padding-top: 0; }
  .queue-title { font-size: 0.95rem; font-weight: 600; margin: 0; }
  .queue-meta { font-size: 0.75rem; color: var(--muted); margin: 0.15rem 0 0; }
  .queue-question { font-size: 0.9rem; font-weight: 600; line-height: 1.45; margin: 0.35rem 0 0; }
  .queue-takeaway { font-size: 0.85rem; line-height: 1.5; margin: 0.35rem 0 0; color: var(--text); }
  .queue-label { font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 0.5rem 0 0.2rem; }
  .queue-evidence { font-size: 0.8rem; line-height: 1.5; color: var(--muted); margin: 0; padding-left: 1.2rem; }
  .queue-angle { font-size: 0.85rem; line-height: 1.5; margin: 0; }
  .queue-actions { display: flex; flex-wrap: wrap; gap: 0.5rem; margin-top: 0.6rem; }
  .queue-actions form { margin: 0; }
  .queue-actions button { min-height: 44px; min-width: 44px; padding: 0 0.9rem; border-radius: 0.5rem; font: inherit; font-size: 0.85rem;
    border: 1px solid var(--border); background: var(--bg); color: var(--text); cursor: pointer; }
  .queue-actions button.primary { background: var(--accent); border-color: var(--accent); color: #fff; font-weight: 600; }
  .queue-actions button:disabled { opacity: 0.4; cursor: default; }
  ol.queue-approved { margin: 0; padding-left: 0; list-style: none; counter-reset: queue; }
  ol.queue-approved > li { counter-increment: queue; min-width: 0; padding: 0.75rem 0; border-top: 1px solid var(--border); }
  ol.queue-approved > li:first-child { border-top: none; padding-top: 0; }
  ol.queue-approved > li::before { content: counter(queue) ". "; color: var(--muted); font-size: 0.8rem; }
  details.queue-skipped summary { cursor: pointer; min-height: 44px; display: flex; align-items: center; font-size: 0.9rem; font-weight: 600; }
  .empty { color: var(--muted); font-size: 0.9rem; margin: 0; line-height: 1.5; }
  @media (max-width: 640px) {
    body { padding: 16px; }
    .queue-actions button { flex: 1 1 auto; }
  }`;

function renderDecideForm(id, action, label, { primary = false, disabled = false, direction = null } = {}) {
  const dir = direction ? `<input type="hidden" name="direction" value="${esc(direction)}">` : "";
  const cls = primary ? ' class="primary"' : "";
  const dis = disabled ? " disabled" : "";
  return `<form method="post" action="/insights/queue/decide">
      <input type="hidden" name="id" value="${esc(id)}">
      <input type="hidden" name="action" value="${esc(action)}">${dir}
      <button type="submit"${cls}${dis}>${esc(label)}</button>
    </form>`;
}

function renderEvidence(evidence) {
  if (!evidence.length) return '<p class="queue-evidence">No evidence listed yet.</p>';
  return `<ul class="queue-evidence">${evidence.map((e) => `<li>${esc(e)}</li>`).join("")}</ul>`;
}

// Every queued insight carries a question and a takeaway (the queue drops any without both), so
// each card shows them under the title.
function renderQuestionAndTakeaway(item) {
  return `<p class="queue-question">${esc(item.question)}</p>
    <p class="queue-takeaway">${esc(item.takeaway)}</p>`;
}

function renderPendingCard(item) {
  return `<article class="queue-card">
    <p class="queue-title">${esc(item.title)}</p>
    <p class="queue-meta">Rank ${esc(item.rank)}</p>
    ${renderQuestionAndTakeaway(item)}
    <p class="queue-label">Evidence</p>
    ${renderEvidence(item.evidence)}
    <p class="queue-label">Benji's angle</p>
    <p class="queue-angle">${esc(item.angle)}</p>
    <div class="queue-actions">
      ${renderDecideForm(item.id, "approve", "Approve", { primary: true })}
      ${renderDecideForm(item.id, "skip", "Skip")}
    </div>
  </article>`;
}

function renderApprovedItem(item, index, count) {
  return `<li>
      <p class="queue-title">${esc(item.title)}</p>
      <p class="queue-meta">Rank ${esc(item.rank)}</p>
      ${renderQuestionAndTakeaway(item)}
      <div class="queue-actions">
        ${renderDecideForm(item.id, "reorder", "Move up", { direction: "up", disabled: index === 0 })}
        ${renderDecideForm(item.id, "reorder", "Move down", { direction: "down", disabled: index === count - 1 })}
        ${renderDecideForm(item.id, "skip", "Skip")}
      </div>
    </li>`;
}

function renderSkippedItem(item) {
  return `<li class="queue-card">
      <p class="queue-title">${esc(item.title)}</p>
      <p class="queue-meta">Rank ${esc(item.rank)}</p>
      ${renderQuestionAndTakeaway(item)}
      <div class="queue-actions">${renderDecideForm(item.id, "restore", "Restore")}</div>
    </li>`;
}

/**
 * @param {{pending: object[], approved: object[], skipped: object[]} | null} view
 *   the grouped queue from buildQueueView(), or null when no snapshot has been pushed yet
 * @param {{totalItems: number}} counts
 * @returns {string} full HTML document
 */
export function renderInsightQueuePage(view, { totalItems = 0 } = {}) {
  let body;
  if (totalItems === 0) {
    body = `<section class="group"><p class="empty">No insights are queued yet. The seed push (skills/orchestrate/push-insight-queue.sh) fills this list from the content engine's seed-insights.md.</p></section>`;
  } else {
    const pending = view.pending.length
      ? view.pending.map(renderPendingCard).join("")
      : '<p class="empty">Nothing waiting for a decision.</p>';
    const approved = view.approved.length
      ? `<ol class="queue-approved">${view.approved
          .map((item, i) => renderApprovedItem(item, i, view.approved.length))
          .join("")}</ol>`
      : '<p class="empty">Nothing approved yet. blog-writer has nothing to write until you approve an insight.</p>';
    const skipped = view.skipped.length
      ? `<details class="queue-skipped"><summary>Skipped (${view.skipped.length})</summary><ul style="padding-left:0;list-style:none;margin:0">${view.skipped
          .map(renderSkippedItem)
          .join("")}</ul></details>`
      : '<p class="empty">No skipped insights.</p>';
    body = `<p class="queue-lede">Approve the insights blog-writer may write, and set their order. blog-writer takes the top approved insight each time it runs. Skipped insights stay here until you restore them.</p>
    <section class="group"><h2>Approved, in writing order</h2>${approved}</section>
    <section class="group"><h2>Waiting for a decision</h2>${pending}</section>
    <section class="group"><h2>Skipped</h2>${skipped}</section>`;
  }
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Insights queue</title>
<style>
${QUEUE_CSS}
</style>
</head>
<body>
${renderNav("insights")}
<h1>Insights queue</h1>
${body}
</body>
</html>`;
}
