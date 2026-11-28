// src/publishing.js — the Publishing tab's snapshot contract. The Mac pushes one JSON snapshot
// (pipeline/publishing_status_push.py in benjis-content-engine) to POST /publishing/push; this module
// validates it and keeps only the fields the page renders. It never reads the pipeline files itself.
//
// Snapshot (version 1):
//   {
//     generated_at: "2026-11-28T17:00:00Z",
//     stages:    [{ id, name, status: ok|waiting|blocked|not_tracked, count, last_at, note }],
//     platforms: [{ channel, sent_today, daily_cap, last_send_at, state: ok|none|skipped|disconnected, note }]
//   }
// Anything outside this shape is rejected (400); unknown extra fields are dropped.

export const PUBLISHING_KV_KEY = "publishing:status";
export const MAX_PUBLISHING_PUSH_BYTES = 64 * 1024;

export const STAGE_STATUSES = ["ok", "waiting", "blocked", "not_tracked"];
export const PLATFORM_STATES = ["ok", "none", "skipped", "disconnected"];

const MAX_STAGES = 12;
const MAX_PLATFORMS = 6;
const MAX_TEXT = 300;
const MAX_COUNT = 100000;
const ISO_RE = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/;

function isText(value, max = MAX_TEXT) {
  return typeof value === "string" && value.length <= max;
}

function isCount(value) {
  return Number.isInteger(value) && value >= 0 && value <= MAX_COUNT;
}

function isIsoOrNull(value) {
  return value === null || (typeof value === "string" && ISO_RE.test(value));
}

function isOptionalText(value) {
  return value === undefined || value === null || isText(value);
}

function normalizeStage(stage) {
  if (!stage || typeof stage !== "object") return null;
  if (!isText(stage.id, 60) || !isText(stage.name, 80)) return null;
  if (!STAGE_STATUSES.includes(stage.status)) return null;
  if (!isCount(stage.count) || !isIsoOrNull(stage.last_at ?? null)) return null;
  if (!isOptionalText(stage.note)) return null;
  return {
    id: stage.id,
    name: stage.name,
    status: stage.status,
    count: stage.count,
    last_at: stage.last_at ?? null,
    note: stage.note ?? "",
  };
}

function normalizePlatform(platform) {
  if (!platform || typeof platform !== "object") return null;
  if (!isText(platform.channel, 40)) return null;
  if (!isCount(platform.sent_today) || !isCount(platform.daily_cap)) return null;
  if (!isIsoOrNull(platform.last_send_at ?? null)) return null;
  if (!PLATFORM_STATES.includes(platform.state)) return null;
  if (!isOptionalText(platform.note)) return null;
  return {
    channel: platform.channel,
    sent_today: platform.sent_today,
    daily_cap: platform.daily_cap,
    last_send_at: platform.last_send_at ?? null,
    state: platform.state,
    note: platform.note ?? "",
  };
}

/**
 * Validates a parsed push body. Returns the normalized snapshot, or null when the shape is wrong.
 * @param {unknown} body
 * @returns {{generated_at: string, stages: object[], platforms: object[]} | null}
 */
export function normalizePublishingSnapshot(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  if (typeof body.generated_at !== "string" || !ISO_RE.test(body.generated_at)) return null;
  if (!Array.isArray(body.stages) || body.stages.length > MAX_STAGES) return null;
  if (!Array.isArray(body.platforms) || body.platforms.length > MAX_PLATFORMS) return null;
  const stages = body.stages.map(normalizeStage);
  const platforms = body.platforms.map(normalizePlatform);
  if (stages.includes(null) || platforms.includes(null)) return null;
  return { generated_at: body.generated_at, stages, platforms };
}

/**
 * Reads the stored KV value back. Returns null when nothing has been pushed yet or the stored
 * value is unreadable (the page then shows its empty state instead of failing).
 * @param {string | null} raw
 * @returns {({generated_at: string, stages: object[], platforms: object[], received_at: string}) | null}
 */
export function loadPublishingRecord(raw) {
  if (typeof raw !== "string" || raw === "") return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  const snapshot = normalizePublishingSnapshot(parsed);
  if (!snapshot) return null;
  const received_at = typeof parsed.received_at === "string" ? parsed.received_at : null;
  return { ...snapshot, received_at };
}
