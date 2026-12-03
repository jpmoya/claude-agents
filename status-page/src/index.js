// src/index.js — router, bearer auth, Google sign-in, rate limiting, response headers.
//
// Routes: POST /beat, GET /status.json, GET /, GET /pipelines, GET /ci, GET /jobs, POST /prs/push, GET /prs
// (src/pending-prs.js), POST /backlog-priority,
// POST /learnings/push, GET /learnings, POST /learnings/edit, POST /learnings/delete,
// POST /publishing/push, GET /publishing, POST /insights/push, GET /insights, POST /insights/queue/push,
// GET /insights/queue, POST /insights/queue/decide, GET /insights/queue/next, POST /insights/queue/written
// (src/insight-queue.js; each takes an optional brand, #874), GET /references, GET /robots.txt, GET /login,
// GET /auth/callback, else 404.
// X-Robots-Tag: noindex is applied in one place to every response.
//
// POST /beat auth is unchanged: a pure-JS constant-time compare (XOR-accumulate, no early
// return — crypto.subtle.timingSafeEqual doesn't exist in the Node test runtime) against both
// TOKEN_MAC and TOKEN_VM, with no early exit; the host label is whichever secret matched, never
// read from the body. Rate limiting is a module-scope Map keyed by CF-Connecting-IP, fixed 60s
// window, bounded eviction, reset via __resetRateLimiter for vitest. Neither /beat's auth nor
// its rate limiter apply to the human-facing routes below. POST /learnings/push reuses this same
// TOKEN_MAC/TOKEN_VM check and rate limiter — it's pushed from the same Mac, by a script that
// reads the same host config as the pipeline reporter (skills/orchestrate/push-learnings.sh), so
// a separate secret would buy no real isolation, just another `wrangler secret put` to forget.
//
// The human-facing routes (GET /, /status.json, /pipelines, /learnings, /references) require a signed session
// cookie (Google OAuth 2.0 Authorization Code flow, see src/auth.js): unauthenticated -> 302 to
// /login -> 302 to Google -> /auth/callback exchanges the code, checks the ALLOWED_EMAILS
// allowlist, and issues the session cookie. See issue #11 / #4 §5 for the pre-existing
// routes/validation tables. POST /learnings/edit and /learnings/delete are behind the same
// session cookie (plain HTML forms, no JS, no new CSRF mechanism — SameSite=Lax already blocks a
// cross-site POST from carrying the cookie, same as every other human-facing write here).

import { validateBeatPayload, validatePendingPrsSnapshot } from "./validate.js";
import {
  renderPage,
  renderPipelines,
  renderCiPage,
  renderJobsPage,
  renderLearnings,
  renderPublishingPage,
  renderInsightsPage,
  renderReferencesPage,
  renderPendingPrsPage,
} from "./render.js";
import {
  PENDING_PRS_KV_KEY,
  MAX_PENDING_PRS_PUSH_BYTES,
  loadPendingPrsRecord,
} from "./pending-prs.js";
import {
  PUBLISHING_KV_KEY,
  MAX_PUBLISHING_PUSH_BYTES,
  normalizePublishingSnapshot,
  loadPublishingRecord,
} from "./publishing.js";
import {
  INSIGHTS_KV_KEY,
  MAX_INSIGHTS_PUSH_BYTES,
  normalizeInsightsSnapshot,
  loadInsightsRecord,
} from "./insights.js";
import { renderInsightQueuePage } from "./insight-queue-render.js";
import { SEED_INSIGHT_QUEUE } from "./insight-seed.js";
import {
  INSIGHT_QUEUE_ITEMS_KEY,
  DEFAULT_INSIGHT_BRAND,
  resolveInsightBrand,
  insightQueueKeys,
  MAX_INSIGHT_QUEUE_PUSH_BYTES,
  INSIGHT_ID_RE,
  normalizeQueuePush,
  loadQueueItems,
  loadQueueState,
  isValidDecision,
  applyDecision,
  markWritten,
  nextApproved,
  buildQueueView,
} from "./insight-queue.js";
import { captureError } from "./capture.js";
import { KEEPALIVE_SECS, computeThresholds } from "./vocab.js";
import { setBacklogPriority, isValidKeyList } from "./backlog-priority.js";
import {
  parseLearningsMarkdown,
  loadLearningsRecord,
  mergePushedLines,
  editLearningEntry,
  deleteLearningEntry,
  MAX_LEARNINGS_PUSH_BYTES,
} from "./learnings.js";
import {
  requireSession,
  isConfiguredSecret as isConfiguredAuthSecret,
  buildGoogleAuthUrl,
  exchangeCodeForTokens,
  fetchGoogleUserinfo,
  isEmailAllowed,
  signSession,
  signState,
  verifyState,
  buildCookie,
  clearCookie,
  parseCookies,
  SESSION_COOKIE_NAME,
  SESSION_MAX_AGE_SECS,
  STATE_COOKIE_NAME,
  STATE_COOKIE_MAX_AGE_SECS,
} from "./auth.js";

const MAX_BEAT_BYTES = 128 * 1024; // 128 KB cap (#62; "> 128 KB" -> 413)
const RATE_LIMIT_WINDOW_MS = 60_000;
const RATE_LIMIT_MAX_PER_WINDOW = 60;
const RATE_LIMIT_EVICTION_BATCH = 1000; // bounded eviction — an isolate can live a long time

let rateLimitState = new Map();

/**
 * Constant-time string compare. No early return on mismatch.
 * @param {string} a
 * @param {string} b
 * @returns {boolean}
 */
export function constantTimeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const len = Math.max(a.length, b.length);
  let diff = a.length ^ b.length;
  for (let i = 0; i < len; i++) {
    const ca = i < a.length ? a.charCodeAt(i) : 0;
    const cb = i < b.length ? b.charCodeAt(i) : 0;
    diff |= ca ^ cb;
  }
  return diff === 0;
}

/** Resets the module-scope rate-limit state. Test-only export so vitest cases aren't order-dependent. */
export function __resetRateLimiter() {
  rateLimitState.clear();
}

/** True if `ip` has exceeded the fixed 60s / 60-request window. Bounds eviction per call. */
function isRateLimited(ip) {
  const now = Date.now();

  let evicted = 0;
  for (const [key, entry] of rateLimitState) {
    if (now - entry.windowStart >= RATE_LIMIT_WINDOW_MS) {
      rateLimitState.delete(key);
      evicted++;
      if (evicted >= RATE_LIMIT_EVICTION_BATCH) break;
    }
  }

  let entry = rateLimitState.get(ip);
  if (!entry || now - entry.windowStart >= RATE_LIMIT_WINDOW_MS) {
    entry = { count: 0, windowStart: now };
    rateLimitState.set(ip, entry);
  }
  entry.count++;
  return entry.count > RATE_LIMIT_MAX_PER_WINDOW;
}

function noindexResponse(body, init = {}) {
  const response = new Response(body, init);
  response.headers.set("X-Robots-Tag", "noindex");
  return response;
}

function extractBearerToken(request) {
  const header = request.headers.get("Authorization") || "";
  const match = /^Bearer\s+(.+)$/.exec(header);
  return match ? match[1] : null;
}

/** True if `secret` is a real configured value, not a missing/blank binding. */
function isConfiguredSecret(secret) {
  return typeof secret === "string" && secret.length > 0;
}

async function handleBeat(request, env) {
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });

  const token = extractBearerToken(request);
  // Both compares always run (no early exit against either secret) — but an unconfigured
  // secret (missing `wrangler secret put`) never matches, even against an empty/missing
  // token, so a deploy that forgot to set TOKEN_MAC/TOKEN_VM fails closed, not open.
  const okMac =
    isConfiguredSecret(env.TOKEN_MAC) &&
    constantTimeEqual(token ?? "", env.TOKEN_MAC);
  const okVm =
    isConfiguredSecret(env.TOKEN_VM) &&
    constantTimeEqual(token ?? "", env.TOKEN_VM);
  let host = null;
  if (okMac) host = "mac";
  else if (okVm) host = "vm";
  if (!host) return noindexResponse(null, { status: 401 });

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_BEAT_BYTES)
    return noindexResponse(null, { status: 413 });

  let parsed;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return noindexResponse(null, { status: 400 });
  }

  const result = validateBeatPayload(parsed);
  if (!result.ok) return noindexResponse(null, { status: 400 });

  // Issue #663 AC1b: a beat that omits `ci_queue` (the reporter dropped it for being stale, or a
  // host that never runs the collector) must not blank out the LAST known value — it should keep
  // aging via its own `as_of`, not disappear. Carry the previous record's `ci_queue` forward
  // unchanged (not re-stamped) when this beat doesn't carry one of its own. Only one extra KV
  // get() per beat, and only on the branch that needs it (a beat that already carries ci_queue
  // never touches this at all).
  const value = { ...result.value };
  if (!('ci_queue' in value)) {
    const previous = parseHostRecord(await env.STATUS.get(`host:${host}`));
    if (previous && typeof previous.ci_queue === 'object' && previous.ci_queue !== null && !Array.isArray(previous.ci_queue)) {
      value.ci_queue = previous.ci_queue;
    }
  }

  const record = { ...value, received_at: new Date().toISOString() };
  await env.STATUS.put(`host:${host}`, JSON.stringify(record));
  return noindexResponse(null, { status: 204 });
}

async function readHostRecords(env) {
  const [macRaw, vmRaw] = await Promise.all([
    env.STATUS.get("host:mac"),
    env.STATUS.get("host:vm"),
  ]);
  return { mac: parseHostRecord(macRaw), vm: parseHostRecord(vmRaw) };
}

function parseHostRecord(raw) {
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

async function handleStatusJson(env) {
  const hosts = await readHostRecords(env);
  const { staleSecs, offlineSecs } = computeThresholds(KEEPALIVE_SECS);
  const body = JSON.stringify({
    v: 1,
    generated_at: new Date().toISOString(),
    keepalive_secs: KEEPALIVE_SECS,
    stale_secs: staleSecs,
    offline_secs: offlineSecs,
    hosts,
  });
  return noindexResponse(body, {
    status: 200,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "max-age=15",
    },
  });
}

async function handleHome(env) {
  const hosts = await readHostRecords(env);
  const thresholds = computeThresholds(KEEPALIVE_SECS);
  const nowEpochSecs = Math.floor(Date.now() / 1000);
  try {
    const html = renderPage(hosts, thresholds, nowEpochSecs);
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "max-age=15",
      },
    });
  } catch (err) {
    // Issue #756 AC12: a render failure (e.g. the Scheduled jobs section on a bad stored record) is
    // captured with release/environment/route tags only — never the record — and answered with a 500.
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/",
    };
    await captureError(err, tags, env);
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

async function handlePipelines(env) {
  try {
    const html = renderPipelines();
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "max-age=15",
      },
    });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/pipelines",
    };
    await captureError(err, tags, env);
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

async function handleReferences(env) {
  try {
    const html = renderReferencesPage();
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "max-age=15",
      },
    });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/references",
    };
    await captureError(err, tags, env);
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

/** GET /ci — issue #649: the CI-queue panel + per-runner table, moved off `/` onto its own tab. */
async function handleCi(env) {
  try {
    const hosts = await readHostRecords(env);
    const thresholds = computeThresholds(KEEPALIVE_SECS);
    const nowEpochSecs = Math.floor(Date.now() / 1000);
    const html = renderCiPage(hosts, thresholds, nowEpochSecs);
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "max-age=15",
      },
    });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/ci",
    };
    await captureError(err, tags, env);
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

/** GET /jobs — issue #756: the hosts' scheduled (cron) jobs on their own tab. */
async function handleJobs(env) {
  try {
    const hosts = await readHostRecords(env);
    const html = renderJobsPage(hosts);
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "max-age=15",
      },
    });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/jobs",
    };
    await captureError(err, tags, env);
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

/**
 * POST /prs/push — the pending-PR snapshot (skills/orchestrate/push-pending-prs.sh, from the supervisor tick
 * on one host). Bearer auth and rate limiter as /learnings/push. The body is validated against
 * validatePendingPrsSnapshot (400 on a wrong shape, 413 over the cap) and replaces KV key prs:pending:items
 * wholesale, never merged: a PR closed since the last run is simply absent from the next snapshot.
 */
async function handlePendingPrsPush(request, env) {
  const route = "/prs/push";
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });
  if (!isBearerAuthorized(request, env)) return noindexResponse(null, { status: 401 });

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_PENDING_PRS_PUSH_BYTES)
    return noindexResponse(null, { status: 413 });

  let parsed;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const result = validatePendingPrsSnapshot(parsed);
  if (!result.ok) return noindexResponse(null, { status: 400 });

  try {
    await env.STATUS.put(
      PENDING_PRS_KV_KEY,
      JSON.stringify({ ...result.value, received_at: new Date().toISOString() }),
    );
  } catch (err) {
    await captureError(
      err,
      { release: env.RELEASE, environment: env.ENVIRONMENT, route },
      env,
    );
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
  return noindexResponse(null, { status: 204 });
}

/** GET /prs — the Pending PRs tab: the last stored snapshot grouped by repo, or the empty state. `no-store`. */
async function handlePendingPrsPage(env) {
  try {
    const record = loadPendingPrsRecord(await env.STATUS.get(PENDING_PRS_KV_KEY));
    const html = renderPendingPrsPage(record, Math.floor(Date.now() / 1000));
    return noindexResponse(html, {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
      },
    });
  } catch (err) {
    await captureError(
      err,
      { release: env.RELEASE, environment: env.ENVIRONMENT, route: "/prs" },
      env,
    );
    return noindexResponse("Internal error", {
      status: 500,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

/**
 * POST /backlog-priority — the authenticated write path the page's &uarr;/&darr; buttons call
 * (src/render.js's BACKLOG_REORDER_SCRIPT). Body: {"keys": ["owner/repo#issue", ...]}, highest
 * priority first (same order the page displays and the `backlog-priority.sh set` command
 * prints). Writes straight to the backlog-priority-registry GitHub issue via the REST API
 * (src/backlog-priority.js) — this Worker can't shell out to `gh`, so it is the second writer of
 * that same issue, not a new primitive. Gated by the same requireSession check as every other
 * human-facing route (checked by the caller in the router below, same as /, /pipelines, /status.json).
 */
async function handleBacklogPriority(request, env) {
  if (!isConfiguredAuthSecret(env.GITHUB_TOKEN)) {
    return noindexResponse("Backlog reorder is not configured yet", {
      status: 503,
      headers: { "Content-Type": "text/plain" },
    });
  }

  let parsed;
  try {
    parsed = JSON.parse(await request.text());
  } catch {
    return noindexResponse(null, { status: 400 });
  }

  const keys = parsed && parsed.keys;
  if (!isValidKeyList(keys)) return noindexResponse(null, { status: 400 });

  try {
    await setBacklogPriority(env.GITHUB_TOKEN, keys);
    return noindexResponse(null, { status: 204 });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/backlog-priority",
    };
    await captureError(err, tags, env);
    return noindexResponse("Could not save the new order", {
      status: 502,
      headers: { "Content-Type": "text/plain" },
    });
  }
}

const LEARNINGS_KV_KEY = "learnings:entries";

async function readLearningsRecord(env) {
  return loadLearningsRecord(await env.STATUS.get(LEARNINGS_KV_KEY));
}

/**
 * POST /learnings/push — the Mac's one-way sync of message-triage-learnings.md into KV
 * (skills/orchestrate/push-learnings.sh). Same bearer auth and rate limiter as /beat; the raw
 * markdown body (capped at 64 KB) is parsed into bullet lines and merged (src/learnings.js) so a
 * line already pushed before is never re-added, even if it was since edited or deleted on the
 * page. KV is only written when the merge actually added a line — a re-push of unchanged content
 * (or a push scheduled more often than the file actually grows) costs nothing against the shared
 * KV write budget report-status.sh's AC12 comment documents, and never risks clobbering a browser
 * delete/edit that landed in KV after this handler's own read.
 */
async function handleLearningsPush(request, env) {
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });

  const token = extractBearerToken(request);
  const okMac =
    isConfiguredSecret(env.TOKEN_MAC) &&
    constantTimeEqual(token ?? "", env.TOKEN_MAC);
  const okVm =
    isConfiguredSecret(env.TOKEN_VM) &&
    constantTimeEqual(token ?? "", env.TOKEN_VM);
  if (!okMac && !okVm) return noindexResponse(null, { status: 401 });

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_LEARNINGS_PUSH_BYTES)
    return noindexResponse(null, { status: 413 });

  const lines = parseLearningsMarkdown(rawBody);
  const record = await readLearningsRecord(env);
  const merged = mergePushedLines(record, lines);
  if (merged.seen.length > record.seen.length) {
    await env.STATUS.put(LEARNINGS_KV_KEY, JSON.stringify(merged));
  }
  return noindexResponse(null, { status: 204 });
}

/** GET /learnings — renders the current KV-stored list. `no-store`: a delete/edit redirects back
 * here and must never show a stale cached copy. */
async function handleLearningsPage(env) {
  const record = await readLearningsRecord(env);
  const html = renderLearnings(record.entries);
  return noindexResponse(html, {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

/** POST /learnings/edit — plain HTML form (id, text). 400 for a missing id or blank text
 * (malformed request); 404 if `id` is well-formed but no longer exists. */
async function handleLearningsEdit(request, env) {
  let form;
  try {
    form = await request.formData();
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const id = form.get("id");
  const text = form.get("text");
  if (typeof id !== "string" || id === "")
    return noindexResponse(null, { status: 400 });
  if (typeof text !== "string" || text.trim() === "")
    return noindexResponse(null, { status: 400 });

  const record = await readLearningsRecord(env);
  const updated = editLearningEntry(record, id, text);
  if (!updated) return noindexResponse(null, { status: 404 });
  await env.STATUS.put(LEARNINGS_KV_KEY, JSON.stringify(updated));
  return redirectTo("/learnings", 303);
}

/** POST /learnings/delete — plain HTML form (id). Display-only: never touches the Mac file, and
 * never clears `seen`, so the next push can't bring the entry back. 404 if `id` no longer exists. */
async function handleLearningsDelete(request, env) {
  let form;
  try {
    form = await request.formData();
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const id = form.get("id");
  if (typeof id !== "string" || id === "")
    return noindexResponse(null, { status: 400 });

  const record = await readLearningsRecord(env);
  const updated = deleteLearningEntry(record, id);
  if (!updated) return noindexResponse(null, { status: 404 });
  await env.STATUS.put(LEARNINGS_KV_KEY, JSON.stringify(updated));
  return redirectTo("/learnings", 303);
}

/**
 * POST /publishing/push — the Mac's one-way snapshot of the content publishing pipeline
 * (benjis-content-engine pipeline/publishing_status_push.py). Same bearer auth and rate limiter as
 * /learnings/push. The JSON body is validated against src/publishing.js (400 on any wrong shape,
 * 413 over the cap) and stored whole under PUBLISHING_KV_KEY; the page only ever renders that.
 */
async function handlePublishingPush(request, env) {
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });

  const token = extractBearerToken(request);
  const okMac =
    isConfiguredSecret(env.TOKEN_MAC) &&
    constantTimeEqual(token ?? "", env.TOKEN_MAC);
  const okVm =
    isConfiguredSecret(env.TOKEN_VM) &&
    constantTimeEqual(token ?? "", env.TOKEN_VM);
  if (!okMac && !okVm) return noindexResponse(null, { status: 401 });

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_PUBLISHING_PUSH_BYTES)
    return noindexResponse(null, { status: 413 });

  let parsed;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const snapshot = normalizePublishingSnapshot(parsed);
  if (!snapshot) return noindexResponse(null, { status: 400 });

  await env.STATUS.put(
    PUBLISHING_KV_KEY,
    JSON.stringify({ ...snapshot, received_at: new Date().toISOString() }),
  );
  return noindexResponse(null, { status: 204 });
}

/** GET /publishing — renders the last pushed snapshot, or the empty state. `no-store`, like /learnings. */
async function handlePublishingPage(env) {
  const record = loadPublishingRecord(await env.STATUS.get(PUBLISHING_KV_KEY));
  return noindexResponse(renderPublishingPage(record), {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

/**
 * POST /insights/push — the Mac's one-way snapshot of the content engine's generated insights
 * (skills/orchestrate/push-insights.sh, read-only from content_items). Same bearer auth and rate
 * limiter as /publishing/push. The body is validated against src/insights.js (400 on any wrong
 * shape, 413 over the cap) and replaces the stored snapshot. KV is written only when the item list
 * actually changed, so an unchanged re-push costs nothing against the shared KV write budget.
 */
async function handleInsightsPush(request, env) {
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });

  const token = extractBearerToken(request);
  const okMac =
    isConfiguredSecret(env.TOKEN_MAC) &&
    constantTimeEqual(token ?? "", env.TOKEN_MAC);
  const okVm =
    isConfiguredSecret(env.TOKEN_VM) &&
    constantTimeEqual(token ?? "", env.TOKEN_VM);
  if (!okMac && !okVm) return noindexResponse(null, { status: 401 });

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_INSIGHTS_PUSH_BYTES)
    return noindexResponse(null, { status: 413 });

  let parsed;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const snapshot = normalizeInsightsSnapshot(parsed);
  if (!snapshot) return noindexResponse(null, { status: 400 });

  const stored = loadInsightsRecord(await env.STATUS.get(INSIGHTS_KV_KEY));
  if (!stored || JSON.stringify(stored.items) !== JSON.stringify(snapshot.items)) {
    await env.STATUS.put(
      INSIGHTS_KV_KEY,
      JSON.stringify({ ...snapshot, received_at: new Date().toISOString() }),
    );
  }
  return noindexResponse(null, { status: 204 });
}

/** GET /insights — renders the last pushed snapshot, or the empty state. `no-store`, like /publishing. */
async function handleInsightsPage(env) {
  const record = loadInsightsRecord(await env.STATUS.get(INSIGHTS_KV_KEY));
  return noindexResponse(renderInsightsPage(record), {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

/**
 * Bearer auth shared by the queue's push/next/written routes: the same TOKEN_MAC/TOKEN_VM
 * constant-time compare as /learnings/push, with no early return between the two.
 */
function isBearerAuthorized(request, env) {
  const token = extractBearerToken(request);
  const okMac =
    isConfiguredSecret(env.TOKEN_MAC) &&
    constantTimeEqual(token ?? "", env.TOKEN_MAC);
  const okVm =
    isConfiguredSecret(env.TOKEN_VM) &&
    constantTimeEqual(token ?? "", env.TOKEN_VM);
  return okMac || okVm;
}

/** The KV pair for `brand`. Only the default brand is filled from the bundled seed. */
async function readQueueRecords(env, brand) {
  const keys = insightQueueKeys(brand);
  const [items, state] = await Promise.all([
    env.STATUS.get(keys.items),
    env.STATUS.get(keys.state),
  ]);
  if (brand !== DEFAULT_INSIGHT_BRAND) {
    return { items: loadQueueItems(items), state: loadQueueState(state) };
  }
  return { items: await ensureQueueSeeded(env, items), state: loadQueueState(state) };
}

/**
 * A fresh deploy fills the queue on its own: when no items have ever been stored, the bundled seed
 * (src/insight-seed.js, generated from seed/seed-insights.md) is written once and used. A stored list
 * is never touched, so approve/skip decisions in the state key always survive. A corrupt stored
 * value is left alone (the page shows empty) rather than overwritten. Default brand only.
 * @returns {Promise<ReturnType<typeof loadQueueItems>>}
 */
async function ensureQueueSeeded(env, raw) {
  if (raw !== null && raw !== undefined) return loadQueueItems(raw, SEED_INSIGHT_QUEUE);
  const seeded = { ...SEED_INSIGHT_QUEUE, received_at: new Date().toISOString() };
  await env.STATUS.put(INSIGHT_QUEUE_ITEMS_KEY, JSON.stringify(seeded));
  return loadQueueItems(JSON.stringify(seeded), SEED_INSIGHT_QUEUE);
}

/** Empty snapshot stands in before the first push, so every route has one shape to work with. */
const EMPTY_QUEUE_ITEMS = { generated_at: null, insights: [], received_at: null };

/**
 * The brand named by a list of raw values (query `brand` or the decide form's `brand` field): none is
 * the default brand, one is validated by pattern, more than one is invalid. Returns null when invalid.
 */
function brandFromValues(values) {
  if (values.length === 0) return DEFAULT_INSIGHT_BRAND;
  if (values.length > 1) return null;
  return resolveInsightBrand(values[0]);
}

function insightQueueTags(env, route, brand) {
  return { release: env.RELEASE, environment: env.ENVIRONMENT, route, brand };
}

/**
 * 400 `bad brand`. Captured with a fixed `invalid` brand tag: the raw value is caller-controlled
 * text and never goes to Slack.
 */
async function badBrandResponse(env, route) {
  await captureError(
    { name: "insight-queue-bad-brand" },
    insightQueueTags(env, route, "invalid"),
    env,
  );
  return noindexResponse("bad brand", {
    status: 400,
    headers: { "Content-Type": "text/plain" },
  });
}

/** A KV read/write failure on a queue key: captured with the brand tag, answered with a 500. */
async function insightQueueFailure(err, env, route, brand) {
  await captureError(err, insightQueueTags(env, route, brand), env);
  return noindexResponse("Internal error", {
    status: 500,
    headers: { "Content-Type": "text/plain" },
  });
}

/**
 * POST /insights/queue/push[?brand=<b>] — the Mac's seed push (skills/orchestrate/push-insight-queue.sh).
 * Bearer auth and rate limiter as /learnings/push. Replaces the brand's item list only; decisions in the
 * state key are never touched. KV is written only when the item list actually changed.
 */
async function handleInsightQueuePush(request, env, url) {
  const route = "/insights/queue/push";
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });
  if (!isBearerAuthorized(request, env)) return noindexResponse(null, { status: 401 });
  const brand = brandFromValues(url.searchParams.getAll("brand"));
  if (!brand) return badBrandResponse(env, route);

  const rawBody = await request.text();
  const byteLength = new TextEncoder().encode(rawBody).length;
  if (byteLength > MAX_INSIGHT_QUEUE_PUSH_BYTES)
    return noindexResponse(null, { status: 413 });

  let parsed;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const snapshot = normalizeQueuePush(parsed);
  if (!snapshot) return noindexResponse(null, { status: 400 });

  const keys = insightQueueKeys(brand);
  const seed = brand === DEFAULT_INSIGHT_BRAND ? SEED_INSIGHT_QUEUE : null;
  try {
    const stored = loadQueueItems(await env.STATUS.get(keys.items), seed);
    if (!stored || JSON.stringify(stored.insights) !== JSON.stringify(snapshot.insights)) {
      await env.STATUS.put(
        keys.items,
        JSON.stringify({ ...snapshot, received_at: new Date().toISOString() }),
      );
    }
  } catch (err) {
    return insightQueueFailure(err, env, route, brand);
  }
  return noindexResponse(null, { status: 204 });
}

/**
 * GET /insights/queue[?brand=<b>] — the grouped queue. `no-store`, like the other human pages. Another
 * brand's page is reachable only by its query string; it names the brand in the heading.
 */
async function handleInsightQueuePage(env, url) {
  const route = "/insights/queue";
  const brand = brandFromValues(url.searchParams.getAll("brand"));
  if (!brand) return badBrandResponse(env, route);
  let records;
  try {
    records = await readQueueRecords(env, brand);
  } catch (err) {
    return insightQueueFailure(err, env, route, brand);
  }
  const snapshot = records.items ?? EMPTY_QUEUE_ITEMS;
  const view = buildQueueView(snapshot, records.state);
  return noindexResponse(
    renderInsightQueuePage(view, { totalItems: snapshot.insights.length, brand }),
    {
      status: 200,
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
      },
    },
  );
}

/**
 * POST /insights/queue/decide — session-gated plain form (id, action, direction, and `brand` for a
 * brand other than the default, carried by the page's hidden field), the same pattern as
 * /learnings/edit: SameSite=Lax blocks a cross-site POST from carrying the cookie, and the response
 * is a 303 back to that brand's page. 400 for a malformed body or brand, 404 for an unknown id, 409
 * for a transition the state doesn't allow.
 */
async function handleInsightQueueDecide(request, env, email, url) {
  const route = "/insights/queue/decide";
  let form;
  try {
    form = await request.formData();
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const formBrands = form.getAll("brand");
  const brand = brandFromValues(
    formBrands.length ? formBrands : url.searchParams.getAll("brand"),
  );
  if (!brand) return badBrandResponse(env, route);
  const field = (name) => {
    const value = form.get(name);
    return typeof value === "string" ? value : undefined;
  };
  const decision = {
    id: field("id"),
    action: field("action"),
    direction: field("direction"),
  };
  if (!isValidDecision(decision)) return noindexResponse(null, { status: 400 });

  try {
    const { items, state } = await readQueueRecords(env, brand);
    const result = applyDecision(
      items ?? EMPTY_QUEUE_ITEMS,
      state,
      decision,
      email,
      new Date().toISOString(),
    );
    if (result.error) return noindexResponse(null, { status: result.error });
    if (JSON.stringify(result.state) !== JSON.stringify(state)) {
      await env.STATUS.put(insightQueueKeys(brand).state, JSON.stringify(result.state));
    }
  } catch (err) {
    return insightQueueFailure(err, env, route, brand);
  }
  const back =
    brand === DEFAULT_INSIGHT_BRAND
      ? "/insights/queue"
      : `/insights/queue?brand=${encodeURIComponent(brand)}`;
  return redirectTo(back, 303);
}

/**
 * GET /insights/queue/next[?brand=<b>] — bearer auth, for blog-writer. 200 with the brand's first
 * approved item in order as JSON, or 204 when nothing is approved (blog-writer then stops with "no
 * approved insights"). `no-store`: the same item is returned until it is marked written.
 */
async function handleInsightQueueNext(request, env, url) {
  const route = "/insights/queue/next";
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });
  if (!isBearerAuthorized(request, env)) return noindexResponse(null, { status: 401 });
  const brand = brandFromValues(url.searchParams.getAll("brand"));
  if (!brand) return badBrandResponse(env, route);

  let next;
  try {
    const { items, state } = await readQueueRecords(env, brand);
    next = nextApproved(items ?? EMPTY_QUEUE_ITEMS, state);
  } catch (err) {
    return insightQueueFailure(err, env, route, brand);
  }
  if (!next) return noindexResponse(null, { status: 204 });
  return noindexResponse(JSON.stringify(next), {
    status: 200,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

/**
 * POST /insights/queue/written[?brand=<b>] — bearer auth, JSON body { id }. Marks an approved item
 * written so it leaves the brand's queue. Idempotent for an item already written. 400 for a malformed
 * body or brand, 404 for an unknown id, 409 for an item that was never approved.
 */
async function handleInsightQueueWritten(request, env, url) {
  const route = "/insights/queue/written";
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  if (isRateLimited(ip)) return noindexResponse(null, { status: 429 });
  if (!isBearerAuthorized(request, env)) return noindexResponse(null, { status: 401 });
  const brand = brandFromValues(url.searchParams.getAll("brand"));
  if (!brand) return badBrandResponse(env, route);

  let parsed;
  try {
    parsed = JSON.parse(await request.text());
  } catch {
    return noindexResponse(null, { status: 400 });
  }
  const id = parsed && typeof parsed === "object" ? parsed.id : undefined;
  if (typeof id !== "string" || !INSIGHT_ID_RE.test(id))
    return noindexResponse(null, { status: 400 });

  try {
    const { items, state } = await readQueueRecords(env, brand);
    const result = markWritten(items ?? EMPTY_QUEUE_ITEMS, state, id, new Date().toISOString());
    if (result.error) return noindexResponse(null, { status: result.error });
    if (JSON.stringify(result.state) !== JSON.stringify(state)) {
      await env.STATUS.put(insightQueueKeys(brand).state, JSON.stringify(result.state));
    }
  } catch (err) {
    return insightQueueFailure(err, env, route, brand);
  }
  return noindexResponse(null, { status: 204 });
}

function handleRobots() {
  return noindexResponse("User-agent: *\nDisallow: /\n", {
    status: 200,
    headers: { "Content-Type": "text/plain" },
  });
}

/** Redirect (302 by default) carrying X-Robots-Tag like every other response (never
 * Response.redirect — its headers are immutable). /learnings/edit and /learnings/delete pass 303
 * (POST -> GET) so a page reload never resubmits the form. */
function redirectTo(location, status = 302) {
  const headers = new Headers({ Location: location });
  return noindexResponse(null, { status, headers });
}

/**
 * Where Google sends the browser back. PUBLIC_ORIGIN (wrangler.jsonc vars) is the
 * host humans use — the Vercel front in vercel-proxy/ — because some ISPs block the
 * IPs *.workers.dev resolves to; through that front the worker only ever sees its own
 * workers.dev URL, so url.origin would send the browser straight back to the blocked
 * host. Falls back to the request origin when the var is unset.
 */
function callbackRedirectUri(url, env) {
  const origin =
    typeof env?.PUBLIC_ORIGIN === "string" && env.PUBLIC_ORIGIN.trim() !== ""
      ? env.PUBLIC_ORIGIN.trim().replace(/\/+$/, "")
      : url.origin;
  return `${origin}/auth/callback`;
}

/** GET /login — starts the Google OAuth flow for the human-facing routes. */
async function handleLogin(request, env) {
  if (
    !isConfiguredAuthSecret(env.GOOGLE_CLIENT_ID) ||
    !isConfiguredAuthSecret(env.SESSION_SECRET)
  ) {
    return noindexResponse("Sign-in is not configured yet", {
      status: 503,
      headers: { "Content-Type": "text/plain" },
    });
  }
  const url = new URL(request.url);
  const state = await signState(crypto.randomUUID(), env.SESSION_SECRET);
  const headers = new Headers();
  headers.append(
    "Set-Cookie",
    buildCookie(STATE_COOKIE_NAME, state, {
      maxAgeSecs: STATE_COOKIE_MAX_AGE_SECS,
    }),
  );
  headers.set(
    "Location",
    buildGoogleAuthUrl(env, callbackRedirectUri(url, env), state),
  );
  return noindexResponse(null, { status: 302, headers });
}

/** GET /auth/callback — exchanges the code, checks the allowlist, issues the session cookie. */
async function handleAuthCallback(request, env) {
  if (
    !isConfiguredAuthSecret(env.GOOGLE_CLIENT_ID) ||
    !isConfiguredAuthSecret(env.GOOGLE_CLIENT_SECRET) ||
    !isConfiguredAuthSecret(env.SESSION_SECRET)
  ) {
    return noindexResponse("Sign-in is not configured yet", {
      status: 503,
      headers: { "Content-Type": "text/plain" },
    });
  }

  const url = new URL(request.url);
  const code = url.searchParams.get("code");
  const returnedState = url.searchParams.get("state");
  const cookies = parseCookies(request);
  const expectedState = cookies[STATE_COOKIE_NAME];

  function failureHeaders(extra) {
    const headers = new Headers(extra);
    headers.append("Set-Cookie", clearCookie(STATE_COOKIE_NAME));
    headers.set("Content-Type", "text/plain");
    return headers;
  }

  if (
    !code ||
    !returnedState ||
    !(
      (expectedState && constantTimeEqual(returnedState, expectedState)) ||
      (await verifyState(returnedState, env.SESSION_SECRET))
    )
  ) {
    // Diagnostic only (#647): the exact reason never reaches the response body or an
    // attacker — just a Slack alert naming which check failed, so the next occurrence is
    // visible without a live wrangler tail.
    const reason = !code
      ? "missing-code"
      : !returnedState
        ? "missing-returned-state"
        : "state-invalid"; // neither the cookie nor the signed state verified
    await captureError(
      { name: `auth-callback-rejected:${reason}` },
      {
        release: env.RELEASE,
        environment: env.ENVIRONMENT,
        route: "/auth/callback",
      },
      env,
    );
    return noindexResponse("Sign-in failed", {
      status: 400,
      headers: failureHeaders(),
    });
  }

  try {
    const tokens = await exchangeCodeForTokens(
      code,
      env,
      callbackRedirectUri(url, env),
    );
    const profile = await fetchGoogleUserinfo(tokens.access_token);
    const email = typeof profile.email === "string" ? profile.email : null;
    const verified =
      profile.email_verified === true || profile.email_verified === "true";

    if (!email || !verified || !isEmailAllowed(email, env.ALLOWED_EMAILS)) {
      return noindexResponse("Not authorized", {
        status: 403,
        headers: failureHeaders(),
      });
    }

    const expiresAt = Math.floor(Date.now() / 1000) + SESSION_MAX_AGE_SECS;
    const sessionValue = await signSession(
      email.trim().toLowerCase(),
      expiresAt,
      env.SESSION_SECRET,
    );

    const headers = new Headers({ Location: "/" });
    headers.append("Set-Cookie", clearCookie(STATE_COOKIE_NAME));
    headers.append(
      "Set-Cookie",
      buildCookie(SESSION_COOKIE_NAME, sessionValue, {
        maxAgeSecs: SESSION_MAX_AGE_SECS,
      }),
    );
    return noindexResponse(null, { status: 302, headers });
  } catch (err) {
    const tags = {
      release: env.RELEASE,
      environment: env.ENVIRONMENT,
      route: "/auth/callback",
    };
    await captureError(err, tags, env);
    return noindexResponse("Sign-in failed", {
      status: 502,
      headers: failureHeaders(),
    });
  }
}

export default {
  /**
   * @param {Request} request
   * @param {{ STATUS: import('./kv-types').KVNamespaceLike, TOKEN_MAC: string, TOKEN_VM: string }} env
   * @param {ExecutionContext} ctx
   * @returns {Promise<Response>}
   */
  async fetch(request, env, ctx) {
    const url = new URL(request.url);

    if (url.pathname === "/beat") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handleBeat(request, env);
    }

    if (url.pathname === "/status.json") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleStatusJson(env);
    }

    if (url.pathname === "/") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleHome(env);
    }

    if (url.pathname === "/pipelines") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handlePipelines(env);
    }

    if (url.pathname === "/references") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleReferences(env);
    }

    if (url.pathname === "/ci") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleCi(env);
    }

    if (url.pathname === "/jobs") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleJobs(env);
    }

    if (url.pathname === "/prs/push") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handlePendingPrsPush(request, env);
    }

    if (url.pathname === "/prs") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handlePendingPrsPage(env);
    }

    if (url.pathname === "/backlog-priority") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleBacklogPriority(request, env);
    }

    if (url.pathname === "/learnings/push") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handleLearningsPush(request, env);
    }

    if (url.pathname === "/learnings") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleLearningsPage(env);
    }

    if (url.pathname === "/learnings/edit") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleLearningsEdit(request, env);
    }

    if (url.pathname === "/learnings/delete") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleLearningsDelete(request, env);
    }

    if (url.pathname === "/publishing/push") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handlePublishingPush(request, env);
    }

    if (url.pathname === "/insights/push") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handleInsightsPush(request, env);
    }

    if (url.pathname === "/insights") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleInsightsPage(env);
    }

    if (url.pathname === "/publishing") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handlePublishingPage(env);
    }

    if (url.pathname === "/insights/queue/push") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handleInsightQueuePush(request, env, url);
    }

    if (url.pathname === "/insights/queue/next") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      return handleInsightQueueNext(request, env, url);
    }

    if (url.pathname === "/insights/queue/written") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      return handleInsightQueueWritten(request, env, url);
    }

    if (url.pathname === "/insights/queue/decide") {
      if (request.method !== "POST")
        return noindexResponse(null, { status: 405 });
      const email = await requireSession(request, env);
      if (!email) return redirectTo("/login");
      return handleInsightQueueDecide(request, env, email, url);
    }

    if (url.pathname === "/insights/queue") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      if (!(await requireSession(request, env))) return redirectTo("/login");
      return handleInsightQueuePage(env, url);
    }

    if (url.pathname === "/login") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      return handleLogin(request, env);
    }

    if (url.pathname === "/auth/callback") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      return handleAuthCallback(request, env);
    }

    if (url.pathname === "/robots.txt") {
      if (request.method !== "GET")
        return noindexResponse(null, { status: 405 });
      return handleRobots();
    }

    return noindexResponse(null, { status: 404 });
  },
};
