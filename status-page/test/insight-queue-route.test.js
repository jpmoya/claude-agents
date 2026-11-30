// Insight queue routes: POST /insights/queue/push, GET /insights/queue, POST /insights/queue/decide,
// GET /insights/queue/next, POST /insights/queue/written. Bearer routes reuse TOKEN_MAC/TOKEN_VM and the
// /learnings/push rate limiter; the page and decide route use the session cookie gate.

import { describe, it, expect, beforeEach } from "vitest";
import worker, { __resetRateLimiter } from "../src/index.js";
import {
  makeEnv,
  getRequest,
  validSessionCookie,
  TOKEN_MAC,
  TOKEN_VM,
  ALLOWED_EMAIL,
} from "./fixtures.js";
import {
  INSIGHT_QUEUE_ITEMS_KEY,
  INSIGHT_QUEUE_STATE_KEY,
} from "../src/insight-queue.js";

const BASE = "https://status.example.workers.dev";
const IP = "203.0.113.10";

beforeEach(() => {
  __resetRateLimiter();
});

function insight(id, rank, overrides = {}) {
  return {
    id,
    rank,
    title: `Topic ${id}`,
    question: `Question for ${id}?`,
    takeaway: `Takeaway for ${id}.`,
    evidence: [`Evidence A for ${id}`, `Evidence B for ${id}`],
    angle: `Angle for ${id}`,
    ...overrides,
  };
}

const SEED = {
  generated_at: "2026-11-28T17:00:00Z",
  insights: [
    insight("seed-01-winter-dry-air", 1),
    insight("seed-02-do-plants-clean-air", 2),
    insight("seed-03-measuring-light", 3),
  ],
};

function bearer(path, { method = "GET", body, token = TOKEN_MAC, ip = IP, cookie = null } = {}) {
  const headers = new Headers({ "CF-Connecting-IP": ip });
  if (token !== null) headers.set("Authorization", `Bearer ${token}`);
  if (cookie) headers.set("Cookie", `session=${cookie}`);
  let payload;
  if (body !== undefined) {
    headers.set("Content-Type", "application/json");
    payload = typeof body === "string" ? body : JSON.stringify(body);
  }
  return new Request(`${BASE}${path}`, { method, headers, body: payload });
}

function formRequest(path, { fields = {}, cookie = validSessionCookie() } = {}) {
  const headers = {
    "CF-Connecting-IP": IP,
    "Content-Type": "application/x-www-form-urlencoded",
  };
  if (cookie) headers["Cookie"] = `session=${cookie}`;
  return new Request(`${BASE}${path}`, {
    method: "POST",
    headers,
    body: new URLSearchParams(fields).toString(),
  });
}

async function push(env, body = SEED, token = TOKEN_MAC) {
  return worker.fetch(
    bearer("/insights/queue/push", { method: "POST", body, token }),
    env,
    {},
  );
}

async function decide(env, fields) {
  return worker.fetch(formRequest("/insights/queue/decide", { fields }), env, {});
}

async function next(env) {
  return worker.fetch(bearer("/insights/queue/next"), env, {});
}

async function written(env, id) {
  return worker.fetch(
    bearer("/insights/queue/written", { method: "POST", body: { id } }),
    env,
    {},
  );
}

function stateOf(env) {
  const raw = env.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY];
  return raw ? JSON.parse(raw) : {};
}

async function seededEnv() {
  const env = makeEnv();
  const res = await push(env);
  expect(res.status).toBe(204);
  return env;
}

describe("POST /insights/queue/push", () => {
  it("401s with no Authorization header and writes nothing", async () => {
    const env = makeEnv();
    const res = await push(env, SEED, null);
    expect(res.status).toBe(401);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("401s with a bad token", async () => {
    const env = makeEnv();
    const res = await push(env, SEED, "not-real");
    expect(res.status).toBe(401);
  });

  it("a session cookie alone cannot push", async () => {
    const env = makeEnv();
    const req = new Request(`${BASE}/insights/queue/push`, {
      method: "POST",
      headers: {
        "CF-Connecting-IP": IP,
        "Content-Type": "application/json",
        Cookie: `session=${validSessionCookie()}`,
      },
      body: JSON.stringify(SEED),
    });
    const res = await worker.fetch(req, env, {});
    expect(res.status).toBe(401);
  });

  it("accepts TOKEN_MAC and TOKEN_VM and stores only the items key", async () => {
    const env = makeEnv();
    expect((await push(env, SEED, TOKEN_MAC)).status).toBe(204);
    expect((await push(env, SEED, TOKEN_VM)).status).toBe(204);
    const stored = JSON.parse(env.STATUS._dump()[INSIGHT_QUEUE_ITEMS_KEY]);
    expect(stored.insights.map((i) => i.id)).toEqual([
      "seed-01-winter-dry-air",
      "seed-02-do-plants-clean-air",
      "seed-03-measuring-light",
    ]);
    expect(stored.received_at).toEqual(expect.any(String));
    expect(env.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY]).toBeUndefined();
  });

  it("400s on invalid JSON", async () => {
    const env = makeEnv();
    const res = await push(env, "{not json");
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("400s on a malformed id, a duplicate id, a bad rank, or a blank title", async () => {
    const cases = [
      { ...SEED, insights: [insight("Bad Id", 1)] },
      { ...SEED, insights: [insight("same", 1), insight("same", 2)] },
      { ...SEED, insights: [insight("seed-01", 0)] },
      { ...SEED, insights: [insight("seed-01", 1, { title: "   " })] },
      { generated_at: "yesterday", insights: [] },
    ];
    for (const body of cases) {
      const env = makeEnv();
      const res = await push(env, body);
      expect(res.status).toBe(400);
      expect(env.STATUS._calls().put).toBe(0);
    }
  });

  it("413s over the 64 KB cap", async () => {
    const env = makeEnv();
    const big = { ...SEED, insights: [insight("seed-01", 1, { angle: "x".repeat(70_000) })] };
    const res = await push(env, big);
    expect(res.status).toBe(413);
  });

  it("pushing the same list twice writes KV once", async () => {
    const env = makeEnv();
    await push(env);
    await push(env);
    expect(env.STATUS._calls().put).toBe(1);
  });

  it("a re-push keeps decisions and replaces the item text", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    const changed = {
      ...SEED,
      insights: [insight("seed-01-winter-dry-air", 1, { title: "Retitled" }), ...SEED.insights.slice(1)],
    };
    await push(env, changed);
    expect(stateOf(env)["seed-01-winter-dry-air"].status).toBe("approved");
    const stored = JSON.parse(env.STATUS._dump()[INSIGHT_QUEUE_ITEMS_KEY]);
    expect(stored.insights[0].title).toBe("Retitled");
  });

  it("a written item does not come back as pending after a re-push", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    await written(env, "seed-02-do-plants-clean-air");
    await push(env, { ...SEED, insights: [...SEED.insights] });
    expect(stateOf(env)["seed-02-do-plants-clean-air"].status).toBe("written");
    const page = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(page).not.toContain("Topic seed-02-do-plants-clean-air");
  });
});

function formPageRequest() {
  return getRequest("/insights/queue");
}

describe("GET /insights/queue", () => {
  it("redirects to /login with no session cookie", async () => {
    const env = makeEnv();
    const res = await worker.fetch(getRequest("/insights/queue", { cookie: null }), env, {});
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
  });

  it("seeds the queue from the bundled list on first view, with no-store caching", async () => {
    const env = makeEnv();
    const res = await worker.fetch(formPageRequest(), env, {});
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const html = await res.text();
    expect(html).not.toContain("No insights are queued yet");
    expect(html).toContain("Rank 3");
    expect(html).toMatch(/<nav[\s\S]*aria-current="page">Insights<\/a>[\s\S]*<\/nav>/);
  });

  it("shows each pending insight with Approve and Skip forms that post to decide", async () => {
    const env = await seededEnv();
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).toContain("Topic seed-01-winter-dry-air");
    expect(html).toContain("Rank 1");
    expect(html).toContain("Question for seed-01-winter-dry-air?");
    expect(html).toContain("Evidence A for seed-01-winter-dry-air");
    expect(html).toContain("Angle for seed-01-winter-dry-air");
    expect(html).toContain('action="/insights/queue/decide"');
    expect(html).toContain('name="action" value="approve"');
    expect(html).toContain('name="action" value="skip"');
  });

  it("shows the question and the takeaway on each card", async () => {
    const env = await seededEnv();
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).toContain('<p class="queue-question">Question for seed-01-winter-dry-air?</p>');
    expect(html).toContain('<p class="queue-takeaway">Takeaway for seed-01-winter-dry-air.</p>');
    expect(html).not.toContain("No question yet");
  });

  it("escapes item text so a title cannot inject markup", async () => {
    const env = makeEnv();
    await push(env, { ...SEED, insights: [insight("seed-01", 1, { title: "<script>alert(1)</script>" })] });
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).not.toContain("<script>alert(1)</script>");
    expect(html).toContain("&lt;script&gt;alert(1)&lt;/script&gt;");
  });

  it("lists approved items in order with move buttons, and skipped items in a restorable list", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    await decide(env, { id: "seed-03-measuring-light", action: "skip" });
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    const first = html.indexOf("Topic seed-01-winter-dry-air");
    const second = html.indexOf("Topic seed-02-do-plants-clean-air");
    expect(first).toBeGreaterThan(-1);
    expect(second).toBeGreaterThan(first);
    expect(html).toContain('value="reorder"');
    expect(html).toContain('value="up"');
    expect(html).toContain('value="down"');
    expect(html).toContain("Skipped (1)");
    expect(html).toContain('value="restore"');
  });

  it("does not list written items", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await written(env, "seed-01-winter-dry-air");
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).not.toContain("Topic seed-01-winter-dry-air");
  });

  it("uses no horizontal-scroll layout: 16px gutter and wrapping action rows", async () => {
    const env = await seededEnv();
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).toMatch(/body \{[^}]*padding: 16px/);
    expect(html).toMatch(/\.queue-actions \{[^}]*flex-wrap: wrap/);
    expect(html).toMatch(/overflow-wrap: anywhere/);
  });
});

describe("POST /insights/queue/decide", () => {
  it("redirects to /login with no session and changes nothing", async () => {
    const env = await seededEnv();
    const noCookie = formRequest("/insights/queue/decide", {
      fields: { id: "seed-01-winter-dry-air", action: "approve" },
      cookie: null,
    });
    const res = await worker.fetch(noCookie, env, {});
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
    expect(stateOf(env)).toEqual({});
  });

  it("a bearer token alone cannot decide", async () => {
    const env = await seededEnv();
    const req = new Request(`${BASE}/insights/queue/decide`, {
      method: "POST",
      headers: {
        "CF-Connecting-IP": IP,
        "Content-Type": "application/x-www-form-urlencoded",
        Authorization: `Bearer ${TOKEN_MAC}`,
      },
      body: "id=seed-01-winter-dry-air&action=approve",
    });
    const res = await worker.fetch(req, env, {});
    expect(res.status).toBe(302);
    expect(stateOf(env)).toEqual({});
  });

  it("400s on a missing or malformed id, an unknown action, or a bad direction", async () => {
    const env = await seededEnv();
    const bad = [
      { action: "approve" },
      { id: "Bad Id", action: "approve" },
      { id: "seed-01-winter-dry-air", action: "publish" },
      { id: "seed-01-winter-dry-air", action: "reorder" },
      { id: "seed-01-winter-dry-air", action: "reorder", direction: "left" },
      { id: "seed-01-winter-dry-air", action: "approve", direction: "up" },
    ];
    for (const fields of bad) {
      const res = await decide(env, fields);
      expect(res.status).toBe(400);
    }
    expect(env.STATUS._calls().put).toBe(1); // only the seed push wrote
  });

  it("404s on an id that is not in the queue", async () => {
    const env = await seededEnv();
    const res = await decide(env, { id: "seed-99-unknown", action: "approve" });
    expect(res.status).toBe(404);
    expect(stateOf(env)).toEqual({});
  });

  it("approve appends to the order, records decided_at and decided_by, and redirects to the page", async () => {
    const env = await seededEnv();
    const res = await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    expect(res.status).toBe(303);
    expect(res.headers.get("Location")).toBe("/insights/queue");
    const entry = stateOf(env)["seed-02-do-plants-clean-air"];
    expect(entry.status).toBe("approved");
    expect(entry.order).toBe(1);
    expect(entry.decided_by).toBe(ALLOWED_EMAIL);
    expect(entry.decided_at).toEqual(expect.any(String));
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    expect(stateOf(env)["seed-01-winter-dry-air"].order).toBe(2);
  });

  it("approve from a non-pending state is 409", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    const res = await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    expect(res.status).toBe(409);
  });

  it("skip works from pending and from approved, and removes an approved item from the order", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    await decide(env, { id: "seed-01-winter-dry-air", action: "skip" });
    expect(stateOf(env)["seed-01-winter-dry-air"].status).toBe("skipped");
    expect(stateOf(env)["seed-01-winter-dry-air"].order).toBeNull();
    await decide(env, { id: "seed-03-measuring-light", action: "skip" });
    expect(stateOf(env)["seed-03-measuring-light"].status).toBe("skipped");
    const next_ = await next(env);
    expect((await next_.json()).id).toBe("seed-02-do-plants-clean-air");
  });

  it("restore works only from skipped and returns the item to pending", async () => {
    const env = await seededEnv();
    expect((await decide(env, { id: "seed-01-winter-dry-air", action: "restore" })).status).toBe(409);
    await decide(env, { id: "seed-01-winter-dry-air", action: "skip" });
    const res = await decide(env, { id: "seed-01-winter-dry-air", action: "restore" });
    expect(res.status).toBe(303);
    expect(stateOf(env)["seed-01-winter-dry-air"].status).toBe("pending");
  });

  it("reorder swaps with the neighbour in the chosen direction", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    await decide(env, { id: "seed-03-measuring-light", action: "approve" });
    await decide(env, { id: "seed-03-measuring-light", action: "reorder", direction: "up" });
    let state = stateOf(env);
    expect(state["seed-03-measuring-light"].order).toBe(2);
    expect(state["seed-02-do-plants-clean-air"].order).toBe(3);
    expect((await next(env)).status).toBe(200);
    await decide(env, { id: "seed-03-measuring-light", action: "reorder", direction: "up" });
    state = stateOf(env);
    expect((await (await next(env)).json()).id).toBe("seed-03-measuring-light");
    expect(state["seed-01-winter-dry-air"].order).toBe(2);
  });

  it("reorder at the edge is a no-op that still redirects and writes nothing", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    const before = env.STATUS._calls().put;
    const res = await decide(env, { id: "seed-01-winter-dry-air", action: "reorder", direction: "up" });
    expect(res.status).toBe(303);
    expect(env.STATUS._calls().put).toBe(before);
  });

  it("reorder from a non-approved state is 409", async () => {
    const env = await seededEnv();
    const res = await decide(env, { id: "seed-01-winter-dry-air", action: "reorder", direction: "down" });
    expect(res.status).toBe(409);
  });

  it("any decision on a written item is 409", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await written(env, "seed-01-winter-dry-air");
    for (const action of ["approve", "skip", "restore"]) {
      const res = await decide(env, { id: "seed-01-winter-dry-air", action });
      expect(res.status).toBe(409);
    }
  });
});

describe("GET /insights/queue/next", () => {
  it("401s with no token, and with a session cookie alone", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    expect((await worker.fetch(bearer("/insights/queue/next", { token: null }), env, {})).status).toBe(401);
    const cookieOnly = bearer("/insights/queue/next", { token: null, cookie: validSessionCookie() });
    expect((await worker.fetch(cookieOnly, env, {})).status).toBe(401);
  });

  it("401s with a bad token", async () => {
    const env = await seededEnv();
    expect((await worker.fetch(bearer("/insights/queue/next", { token: "nope" }), env, {})).status).toBe(401);
  });

  it("204s when nothing is approved, including before any push", async () => {
    const empty = makeEnv();
    expect((await next(empty)).status).toBe(204);
    const env = await seededEnv();
    expect((await next(env)).status).toBe(204);
  });

  it("returns the first approved item in order as JSON, with the seed fields", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    await decide(env, { id: "seed-03-measuring-light", action: "approve" });
    const res = await next(env);
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    expect(await res.json()).toEqual({
      id: "seed-02-do-plants-clean-air",
      rank: 2,
      title: "Topic seed-02-do-plants-clean-air",
      question: "Question for seed-02-do-plants-clean-air?",
      takeaway: "Takeaway for seed-02-do-plants-clean-air.",
      evidence: ["Evidence A for seed-02-do-plants-clean-air", "Evidence B for seed-02-do-plants-clean-air"],
      angle: "Angle for seed-02-do-plants-clean-air",
    });
  });

  it("does not return pending or skipped items", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "skip" });
    expect((await next(env)).status).toBe(204);
  });

  it("keeps returning the same item until it is marked written, and changes nothing", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    const puts = env.STATUS._calls().put;
    const a = await (await next(env)).json();
    const b = await (await next(env)).json();
    expect(a.id).toBe(b.id);
    expect(env.STATUS._calls().put).toBe(puts);
  });
});

describe("POST /insights/queue/written", () => {
  it("401s with no token, and with a session cookie alone", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    const noToken = bearer("/insights/queue/written", {
      method: "POST",
      body: { id: "seed-01-winter-dry-air" },
      token: null,
    });
    expect((await worker.fetch(noToken, env, {})).status).toBe(401);
    const cookieOnly = bearer("/insights/queue/written", {
      method: "POST",
      body: { id: "seed-01-winter-dry-air" },
      token: null,
      cookie: validSessionCookie(),
    });
    expect((await worker.fetch(cookieOnly, env, {})).status).toBe(401);
    expect(stateOf(env)["seed-01-winter-dry-air"].status).toBe("approved");
  });

  it("400s on invalid JSON, a missing id, or a malformed id", async () => {
    const env = await seededEnv();
    const cases = ["{not json", {}, { id: "Bad Id" }];
    for (const body of cases) {
      const res = await worker.fetch(
        bearer("/insights/queue/written", { method: "POST", body }),
        env,
        {},
      );
      expect(res.status).toBe(400);
    }
  });

  it("404s on an id that is not in the queue", async () => {
    const env = await seededEnv();
    expect((await written(env, "seed-99-unknown")).status).toBe(404);
  });

  it("409s for a pending or skipped item (only approved items are written)", async () => {
    const env = await seededEnv();
    expect((await written(env, "seed-01-winter-dry-air")).status).toBe(409);
    await decide(env, { id: "seed-01-winter-dry-air", action: "skip" });
    expect((await written(env, "seed-01-winter-dry-air")).status).toBe(409);
  });

  it("removes the item from the queue: next moves on, and the page drops it", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await decide(env, { id: "seed-02-do-plants-clean-air", action: "approve" });
    const res = await written(env, "seed-01-winter-dry-air");
    expect(res.status).toBe(204);
    expect(stateOf(env)["seed-01-winter-dry-air"].status).toBe("written");
    expect((await (await next(env)).json()).id).toBe("seed-02-do-plants-clean-air");
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).not.toContain("Topic seed-01-winter-dry-air");
  });

  it("is idempotent: a second mark on the same item is 204 and writes nothing", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await written(env, "seed-01-winter-dry-air");
    const puts = env.STATUS._calls().put;
    expect((await written(env, "seed-01-winter-dry-air")).status).toBe(204);
    expect(env.STATUS._calls().put).toBe(puts);
  });

  it("with the queue empty afterwards, next returns 204 (blog-writer's stop signal)", async () => {
    const env = await seededEnv();
    await decide(env, { id: "seed-01-winter-dry-air", action: "approve" });
    await written(env, "seed-01-winter-dry-air");
    expect((await next(env)).status).toBe(204);
  });
});

describe("method and route wiring", () => {
  it("rejects the wrong methods on each queue route with 405", async () => {
    const env = makeEnv();
    const checks = [
      ["/insights/queue/push", "GET"],
      ["/insights/queue/next", "POST"],
      ["/insights/queue/written", "GET"],
      ["/insights/queue/decide", "GET"],
      ["/insights/queue", "POST"],
    ];
    for (const [path, method] of checks) {
      const res = await worker.fetch(
        new Request(`${BASE}${path}`, {
          method,
          headers: { "CF-Connecting-IP": IP, Authorization: `Bearer ${TOKEN_MAC}`, Cookie: `session=${validSessionCookie()}` },
          body: method === "POST" ? "" : undefined,
        }),
        env,
        {},
      );
      expect(res.status).toBe(405);
    }
  });

  it("every page response carries X-Robots-Tag noindex", async () => {
    const env = makeEnv();
    const res = await worker.fetch(formPageRequest(), env, {});
    expect(res.headers.get("X-Robots-Tag")).toContain("noindex");
  });
});


describe("backfill of items stored before question and takeaway existed", () => {
  it("completes a stored item from the bundled seed by id, and drops one the seed cannot complete", async () => {
    const legacy = {
      generated_at: "2026-11-23T00:00:00Z",
      received_at: "2026-11-23T00:00:00Z",
      insights: [
        { id: "seed-01-winter-heating-dry-air-and-office-plants", rank: 1, title: "Winter", question: null, evidence: [], angle: "A" },
        { id: "seed-06-pet-friendly-offices-toxic-plants", rank: 6, title: "Pets", question: null, evidence: [], angle: "B" },
      ],
    };
    const env = makeEnv();
    await env.STATUS.put(INSIGHT_QUEUE_ITEMS_KEY, JSON.stringify(legacy));
    const html = await (await worker.fetch(formPageRequest(), env, {})).text();
    expect(html).toContain("Why do our office plants get brown tips every winter");
    expect(html).toContain("Health Canada");
    expect(html).not.toContain("Pet-friendly offices");
  });
});
