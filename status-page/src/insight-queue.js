// src/insight-queue.js — the insight queue that blog-writer takes its seed rows from. Two KV keys,
// each written by exactly one path, so a re-push can never clobber a browser decision (the same
// reason /learnings/push never touches the browser's edits):
//
//   insights:queue:items  — written only by POST /insights/queue/push (the seed push script,
//                           skills/orchestrate/push-insight-queue.sh). A replace, not a merge.
//   insights:queue:state  — written only by POST /insights/queue/decide (session) and
//                           POST /insights/queue/written (bearer). Keyed by insight id.
//
// Items snapshot (version 1):
//   { generated_at: "2026-11-28T17:00:00Z",
//     insights: [{ id, rank, title, question: string, takeaway: string, evidence: [string], angle }] }
// question and takeaway are both required: an insight without them is not a true insight and is
// never queued. Items stored before those fields existed are completed from the bundled seed on
// read (loadQueueItems with a seed), and dropped when the seed has no text for them either.
//
// State entry: { status: pending|approved|skipped|written, order: int | null, decided_at, decided_by,
//   written_at? }. An id with no state entry is pending. `order` only matters for approved items;
// approve appends (max + 1), reorder swaps with the neighbour, skip/restore/written clear it.
//
// Transitions (anything else is 409): approve from pending; skip from pending or approved;
// restore from skipped; reorder (up|down) from approved, a no-op at the edge; written from approved
// (idempotent once written). Unknown ids are 404. Written items never come back into the queue,
// because the seed push only replaces `items` and the state entry survives it.
//
// Brands (#874): every queue route takes an optional brand. Absent or `benjis` uses the two keys above,
// unchanged; any other brand <b> gets its own pair, insights:queue:<b>:items and
// insights:queue:<b>:state, with no bundled seed. The Worker cannot read the brand profiles, so a
// brand is validated by pattern only (INSIGHT_BRAND_RE).

export const INSIGHT_QUEUE_ITEMS_KEY = "insights:queue:items";
export const INSIGHT_QUEUE_STATE_KEY = "insights:queue:state";
export const DEFAULT_INSIGHT_BRAND = "benjis";
export const INSIGHT_BRAND_RE = /^[a-z0-9][a-z0-9-]{0,31}$/;
export const MAX_INSIGHT_QUEUE_PUSH_BYTES = 64 * 1024;

export const INSIGHT_ID_RE = /^[a-z0-9][a-z0-9-]{0,63}$/;
export const DECISION_ACTIONS = ["approve", "skip", "restore", "reorder"];
export const DIRECTIONS = ["up", "down"];
export const QUEUE_STATUSES = ["pending", "approved", "skipped", "written"];

/**
 * The brand a request names. Absent (null/undefined) is the default brand; anything that fails the
 * pattern, including the empty string, is null (the caller answers 400 `bad brand`).
 * @param {string | null | undefined} raw
 * @returns {string | null}
 */
export function resolveInsightBrand(raw) {
  if (raw === null || raw === undefined) return DEFAULT_INSIGHT_BRAND;
  return typeof raw === "string" && INSIGHT_BRAND_RE.test(raw) ? raw : null;
}

/**
 * The KV key pair for a validated brand. The default brand keeps the original keys.
 * @param {string} brand
 * @returns {{items: string, state: string}}
 */
export function insightQueueKeys(brand) {
  if (brand === DEFAULT_INSIGHT_BRAND) {
    return { items: INSIGHT_QUEUE_ITEMS_KEY, state: INSIGHT_QUEUE_STATE_KEY };
  }
  return { items: `insights:queue:${brand}:items`, state: `insights:queue:${brand}:state` };
}

const ISO_RE = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/;
const MAX_INSIGHTS = 50;
const MAX_RANK = 9999;
const MAX_TITLE = 200;
const MAX_QUESTION = 500;
const MAX_TAKEAWAY = 1000;
const MAX_EVIDENCE_ITEMS = 10;
const MAX_TEXT = 500;

function isText(value, max) {
  return typeof value === "string" && value.length <= max;
}

function normalizeInsight(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  if (typeof raw.id !== "string" || !INSIGHT_ID_RE.test(raw.id)) return null;
  if (!Number.isInteger(raw.rank) || raw.rank < 1 || raw.rank > MAX_RANK) return null;
  if (!isText(raw.title, MAX_TITLE) || raw.title.trim() === "") return null;
  if (!isText(raw.question, MAX_QUESTION) || raw.question.trim() === "") return null;
  if (!isText(raw.takeaway, MAX_TAKEAWAY) || raw.takeaway.trim() === "") return null;
  if (!Array.isArray(raw.evidence) || raw.evidence.length > MAX_EVIDENCE_ITEMS) return null;
  if (!raw.evidence.every((e) => isText(e, MAX_TEXT))) return null;
  if (!isText(raw.angle, MAX_TEXT)) return null;
  return {
    id: raw.id,
    rank: raw.rank,
    title: raw.title,
    question: raw.question,
    takeaway: raw.takeaway,
    evidence: raw.evidence,
    angle: raw.angle,
  };
}

/**
 * Validates a parsed seed push. Returns the normalized snapshot, or null when the shape is wrong
 * (including a duplicate id). Unknown extra fields are dropped.
 * @param {unknown} body
 * @returns {{generated_at: string, insights: object[]} | null}
 */
export function normalizeQueuePush(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  if (typeof body.generated_at !== "string" || !ISO_RE.test(body.generated_at)) return null;
  if (!Array.isArray(body.insights) || body.insights.length > MAX_INSIGHTS) return null;
  const insights = body.insights.map(normalizeInsight);
  if (insights.includes(null)) return null;
  const ids = new Set(insights.map((i) => i.id));
  if (ids.size !== insights.length) return null;
  return { generated_at: body.generated_at, insights };
}

function nonBlank(value) {
  return typeof value === "string" && value.trim() !== "" ? value : null;
}

/**
 * Completes stored insights that predate the question/takeaway fields from the seed, matched by id.
 * An insight still without both after that is left out, so the queue only ever holds true insights.
 */
function backfillFromSeed(insights, seed) {
  const seedById = new Map((seed?.insights ?? []).map((i) => [i.id, i]));
  const out = [];
  for (const item of insights) {
    if (!item || typeof item !== "object" || Array.isArray(item)) {
      out.push(item);
      continue;
    }
    const fallback = seedById.get(item.id) ?? {};
    const question = nonBlank(item.question) ?? nonBlank(fallback.question);
    const takeaway = nonBlank(item.takeaway) ?? nonBlank(fallback.takeaway);
    if (!question || !takeaway) continue;
    out.push({ ...item, question, takeaway });
  }
  return out;
}

/**
 * @param {string | null} raw
 * @param {{insights: object[]} | null} [seed] the bundled seed snapshot, used to backfill items
 *   stored without a question or takeaway
 * @returns {({generated_at: string, insights: object[], received_at: string | null}) | null}
 */
export function loadQueueItems(raw, seed = null) {
  if (typeof raw !== "string" || raw === "") return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || !Array.isArray(parsed.insights)) return null;
  const snapshot = normalizeQueuePush({ ...parsed, insights: backfillFromSeed(parsed.insights, seed) });
  if (!snapshot) return null;
  const received_at = typeof parsed.received_at === "string" ? parsed.received_at : null;
  return { ...snapshot, received_at };
}

/**
 * Reads the state record. Entries with an unknown status or a malformed order are dropped, so a
 * corrupt value degrades to "pending" instead of breaking the page.
 * @param {string | null} raw
 * @returns {Record<string, {status: string, order: number | null, decided_at: string | null, decided_by: string | null, written_at?: string}>}
 */
export function loadQueueState(raw) {
  if (typeof raw !== "string" || raw === "") return {};
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return {};
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
  const state = {};
  for (const [id, entry] of Object.entries(parsed)) {
    if (!INSIGHT_ID_RE.test(id) || !entry || typeof entry !== "object") continue;
    if (!QUEUE_STATUSES.includes(entry.status)) continue;
    if (entry.order !== null && !Number.isInteger(entry.order)) continue;
    state[id] = entry;
  }
  return state;
}

/** Checks the decide body's shape. Returns true when it is valid. */
export function isValidDecision({ id, action, direction }) {
  if (typeof id !== "string" || !INSIGHT_ID_RE.test(id)) return false;
  if (!DECISION_ACTIONS.includes(action)) return false;
  if (action === "reorder") return DIRECTIONS.includes(direction);
  return direction === undefined || direction === null || direction === "";
}

function statusOf(state, id) {
  return Object.prototype.hasOwnProperty.call(state, id) ? state[id].status : "pending";
}

function orderOf(state, id) {
  return Object.prototype.hasOwnProperty.call(state, id) ? state[id].order : null;
}

function hasItem(items, id) {
  return items.insights.some((i) => i.id === id);
}

/** Approved items that still exist in the current snapshot, in queue order. */
function approvedInOrder(items, state) {
  return items.insights
    .filter((i) => statusOf(state, i.id) === "approved")
    .map((i) => ({ item: i, order: orderOf(state, i.id) }))
    .sort((a, b) => a.order - b.order)
    .map((x) => x.item);
}

function nextOrder(items, state) {
  const orders = items.insights
    .filter((i) => statusOf(state, i.id) === "approved")
    .map((i) => orderOf(state, i.id));
  return orders.length ? Math.max(...orders) + 1 : 1;
}

/**
 * Applies one decide action. Returns { state } with the new state object, or { error: 404 | 409 }.
 * Validation of the body shape happens in isValidDecision, before this is called.
 * @param {{insights: object[]}} items
 * @param {object} state
 * @param {{id: string, action: string, direction?: string}} decision
 * @param {string} email the signed-in session's email, recorded as decided_by
 * @param {string} nowIso
 */
export function applyDecision(items, state, { id, action, direction }, email, nowIso) {
  if (!hasItem(items, id)) return { error: 404 };
  const current = statusOf(state, id);
  if (current === "written") return { error: 409 };
  const next = { ...state };
  const record = (status, order) => {
    next[id] = { status, order, decided_at: nowIso, decided_by: email };
  };

  if (action === "approve") {
    if (current !== "pending") return { error: 409 };
    record("approved", nextOrder(items, state));
  } else if (action === "skip") {
    if (current !== "pending" && current !== "approved") return { error: 409 };
    record("skipped", null);
  } else if (action === "restore") {
    if (current !== "skipped") return { error: 409 };
    record("pending", null);
  } else if (action === "reorder") {
    if (current !== "approved") return { error: 409 };
    const ordered = approvedInOrder(items, state);
    const index = ordered.findIndex((i) => i.id === id);
    const neighbourIndex = direction === "up" ? index - 1 : index + 1;
    if (neighbourIndex < 0 || neighbourIndex >= ordered.length) return { state };
    const neighbour = ordered[neighbourIndex].id;
    const mine = orderOf(state, id);
    const theirs = orderOf(state, neighbour);
    next[id] = { ...state[id], order: theirs, decided_at: nowIso, decided_by: email };
    next[neighbour] = { ...state[neighbour], order: mine };
  }
  return { state: next };
}

/**
 * Marks an approved item written. Idempotent for an item already written. Returns { state } or
 * { error: 404 | 409 }.
 * @param {{insights: object[]}} items
 * @param {object} state
 * @param {string} id
 * @param {string} nowIso
 */
export function markWritten(items, state, id, nowIso) {
  if (!hasItem(items, id) && !Object.prototype.hasOwnProperty.call(state, id)) {
    return { error: 404 };
  }
  const current = statusOf(state, id);
  if (current === "written") return { state };
  if (current !== "approved") return { error: 409 };
  const prev = state[id];
  return {
    state: {
      ...state,
      [id]: {
        status: "written",
        order: null,
        decided_at: prev.decided_at,
        decided_by: prev.decided_by,
        written_at: nowIso,
      },
    },
  };
}

/**
 * The first approved item in queue order that still exists in the snapshot, or null when the
 * queue is empty. This is the seed row blog-writer takes.
 */
export function nextApproved(items, state) {
  const first = approvedInOrder(items, state)[0];
  if (!first) return null;
  return {
    id: first.id,
    rank: first.rank,
    title: first.title,
    question: first.question,
    takeaway: first.takeaway,
    evidence: first.evidence,
    angle: first.angle,
  };
}

/**
 * Groups the snapshot by status for the page: pending by rank, approved in queue order, skipped by
 * rank. Written items are left out.
 */
export function buildQueueView(items, state) {
  const byRank = (a, b) => a.rank - b.rank;
  const pending = items.insights.filter((i) => statusOf(state, i.id) === "pending").sort(byRank);
  const skipped = items.insights.filter((i) => statusOf(state, i.id) === "skipped").sort(byRank);
  const approved = approvedInOrder(items, state);
  return { pending, approved, skipped };
}
