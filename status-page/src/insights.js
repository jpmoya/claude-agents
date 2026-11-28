// src/insights.js — the Insights tab's snapshot contract. A script on JP's Mac
// (skills/orchestrate/push-insights.sh) reads the content_items table of the content_engine
// database on the VM, read-only, and POSTs one JSON snapshot to POST /insights/push. This module
// validates it and keeps only the fields the page renders. The Worker never touches the database.
//
// Snapshot (version 1):
//   {
//     generated_at: "2026-11-28T17:00:00Z",
//     items: [{
//       id, title, kind: internal|public_page,
//       status: draft|qa_failed|needs_review|approved|published,
//       created_at: "2026-11-27T10:00:00+00:00" | null,
//       body_md: "..." | null,
//       citations: [ "plain text" | { title, url } ]
//     }]
//   }
// Anything outside this shape is rejected (400); unknown extra fields are dropped. The snapshot is
// a replace, not a merge: each push is the full current list.

export const INSIGHTS_KV_KEY = "insights:snapshot";
export const MAX_INSIGHTS_PUSH_BYTES = 512 * 1024;

export const INSIGHT_KINDS = ["internal", "public_page"];
export const INSIGHT_STATUSES = ["draft", "qa_failed", "needs_review", "approved", "published"];

const MAX_ITEMS = 200;
const MAX_TITLE = 300;
const MAX_ID = 64;
const MAX_BODY = 50_000;
const MAX_CITATIONS = 50;
const MAX_CITATION_TEXT = 500;
const MAX_CREATED_AT = 40;
const ISO_RE = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)$/;

function isText(value, max) {
  return typeof value === "string" && value.length <= max;
}

function normalizeCitation(citation) {
  if (typeof citation === "string") {
    if (!isText(citation, MAX_CITATION_TEXT)) return null;
    return { title: citation, url: null };
  }
  if (!citation || typeof citation !== "object" || Array.isArray(citation)) return null;
  const title = citation.title ?? null;
  const url = citation.url ?? null;
  if (title !== null && !isText(title, MAX_TITLE)) return null;
  if (url !== null && !isText(url, MAX_CITATION_TEXT)) return null;
  if (title === null && url === null) return null;
  return { title, url };
}

function normalizeItem(item) {
  if (!item || typeof item !== "object" || Array.isArray(item)) return null;
  if (!isText(item.id, MAX_ID) || !isText(item.title, MAX_TITLE)) return null;
  if (!INSIGHT_KINDS.includes(item.kind)) return null;
  if (!INSIGHT_STATUSES.includes(item.status)) return null;
  const createdAt = item.created_at ?? null;
  if (createdAt !== null && !(isText(createdAt, MAX_CREATED_AT) && ISO_RE.test(createdAt))) return null;
  const body = item.body_md ?? null;
  if (body !== null && !isText(body, MAX_BODY)) return null;
  const rawCitations = item.citations ?? [];
  if (!Array.isArray(rawCitations) || rawCitations.length > MAX_CITATIONS) return null;
  const citations = rawCitations.map(normalizeCitation);
  if (citations.includes(null)) return null;
  return {
    id: item.id,
    title: item.title,
    kind: item.kind,
    status: item.status,
    created_at: createdAt,
    body_md: body,
    citations,
  };
}

/**
 * Validates a parsed push body. Returns the normalized snapshot, or null when the shape is wrong.
 * @param {unknown} body
 * @returns {{generated_at: string, items: object[]} | null}
 */
export function normalizeInsightsSnapshot(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  if (typeof body.generated_at !== "string" || !ISO_RE.test(body.generated_at)) return null;
  if (!Array.isArray(body.items) || body.items.length > MAX_ITEMS) return null;
  const items = body.items.map(normalizeItem);
  if (items.includes(null)) return null;
  return { generated_at: body.generated_at, items };
}

/**
 * Reads the stored KV value back. Returns null when nothing has been pushed yet or the stored
 * value is unreadable (the page then shows its empty state instead of failing).
 * @param {string | null} raw
 * @returns {({generated_at: string, items: object[], received_at: string | null}) | null}
 */
export function loadInsightsRecord(raw) {
  if (typeof raw !== "string" || raw === "") return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  const snapshot = normalizeInsightsSnapshot(parsed);
  if (!snapshot) return null;
  const received_at = typeof parsed.received_at === "string" ? parsed.received_at : null;
  return { ...snapshot, received_at };
}

/**
 * Only http(s) URLs become links; anything else (javascript:, data:, relative) is shown as text.
 * @param {unknown} url
 * @returns {boolean}
 */
export function isSafeCitationUrl(url) {
  return typeof url === "string" && /^https?:\/\/[^\s]+$/i.test(url);
}
