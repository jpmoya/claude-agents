// POST /publishing/push and GET /publishing — the Publishing tab. Push reuses /learnings/push's
// bearer auth (TOKEN_MAC/TOKEN_VM) and rate limiter; the page reuses the session gate of /learnings.
// Expected values are hand-written from the ticket, never read back from the code under test.

import { describe, it, expect, beforeEach } from "vitest";
import worker, { __resetRateLimiter } from "../src/index.js";
import { normalizePublishingSnapshot } from "../src/publishing.js";
import { createMockKV } from "./mock-kv.js";
import {
  makeEnv,
  getRequest,
  validSessionCookie,
  TOKEN_MAC,
  TOKEN_VM,
} from "./fixtures.js";

const PUBLISHING_KEY = "publishing:status";

beforeEach(() => {
  __resetRateLimiter();
});

const STAGE_NAMES = [
  "Ideas and research",
  "Draft",
  "SEO and AEO check",
  "Hero image",
  "Website PR and publish",
  "Buffer queue",
  "Social posts",
];

function validSnapshot(overrides = {}) {
  return {
    generated_at: "2026-11-28T17:00:00Z",
    stages: STAGE_NAMES.map((name, i) => ({
      id: `stage-${i}`,
      name,
      status: i < 3 ? "ok" : "not_tracked",
      count: i,
      last_at: i < 3 ? "2026-11-28T16:30:00Z" : null,
      note: "",
    })),
    platforms: [
      {
        channel: "LinkedIn",
        sent_today: 6,
        daily_cap: 1,
        last_send_at: "2026-11-28T16:54:05Z",
        state: "ok",
        note: "",
      },
      {
        channel: "Instagram",
        sent_today: 0,
        daily_cap: 1,
        last_send_at: null,
        state: "disconnected",
        note: "Disconnected in Buffer",
      },
    ],
    ...overrides,
  };
}

function pushRequest({
  body,
  token = TOKEN_MAC,
  ip = "203.0.113.20",
  headers = {},
} = {}) {
  const h = new Headers({
    "CF-Connecting-IP": ip,
    "Content-Type": "application/json",
    ...headers,
  });
  if (token !== null) h.set("Authorization", `Bearer ${token}`);
  return new Request("https://status.example.workers.dev/publishing/push", {
    method: "POST",
    headers: h,
    body,
  });
}

describe("POST /publishing/push — auth", () => {
  it("401s with no Authorization header, and changes nothing", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: null }),
      env,
      {},
    );
    expect(res.status).toBe(401);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("401s with a bad token", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: "not-real" }),
      env,
      {},
    );
    expect(res.status).toBe(401);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("a session cookie alone cannot push", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({
        body: JSON.stringify(validSnapshot()),
        token: null,
        headers: { Cookie: `session=${validSessionCookie()}` },
      }),
      env,
      {},
    );
    expect(res.status).toBe(401);
  });

  it("accepts TOKEN_MAC and stores the snapshot under publishing:status", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: TOKEN_MAC }),
      env,
      {},
    );
    expect(res.status).toBe(204);
    const stored = JSON.parse(env.STATUS._dump()[PUBLISHING_KEY]);
    expect(stored.generated_at).toBe("2026-11-28T17:00:00Z");
    expect(stored.stages.map((s) => s.name)).toEqual(STAGE_NAMES);
    expect(stored.platforms[0]).toMatchObject({ channel: "LinkedIn", sent_today: 6, daily_cap: 1 });
    expect(typeof stored.received_at).toBe("string");
  });

  it("accepts a valid TOKEN_VM too", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: TOKEN_VM }),
      env,
      {},
    );
    expect(res.status).toBe(204);
  });

  it("is rate-limited per IP like /learnings/push", async () => {
    const env = makeEnv();
    let last;
    for (let i = 0; i < 61; i++) {
      last = await worker.fetch(
        pushRequest({ body: JSON.stringify(validSnapshot()), token: "not-real", ip: "203.0.113.99" }),
        env,
        {},
      );
    }
    expect(last.status).toBe(429);
  });
});

describe("POST /publishing/push — body", () => {
  it("400s on a body that is not JSON, and changes nothing", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: "- not json", token: TOKEN_MAC }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("400s when generated_at is missing", async () => {
    const env = makeEnv();
    const { generated_at, ...rest } = validSnapshot();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(rest), token: TOKEN_MAC }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("400s on an unknown stage status", async () => {
    const env = makeEnv();
    const snap = validSnapshot();
    snap.stages[0].status = "<script>";
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(snap), token: TOKEN_MAC }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("413s a body over the 64 KB cap, and changes nothing", async () => {
    const env = makeEnv();
    const snap = validSnapshot({ generated_at: "2026-11-28T17:00:00Z" });
    snap.stages[0].note = "x".repeat(64 * 1024);
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(snap), token: TOKEN_MAC }),
      env,
      {},
    );
    expect(res.status).toBe(413);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("drops fields outside the contract before storing", async () => {
    const env = makeEnv();
    const snap = validSnapshot({ extra: "not part of the contract" });
    snap.stages[0].raw_token = "should-not-be-stored";
    await worker.fetch(
      pushRequest({ body: JSON.stringify(snap), token: TOKEN_MAC }),
      env,
      {},
    );
    const raw = env.STATUS._dump()[PUBLISHING_KEY];
    expect(raw).not.toContain("not part of the contract");
    expect(raw).not.toContain("should-not-be-stored");
  });

  it("returns 405 for GET and carries X-Robots-Tag: noindex", async () => {
    const env = makeEnv();
    const get = await worker.fetch(
      new Request("https://status.example.workers.dev/publishing/push", { method: "GET" }),
      env,
      {},
    );
    expect(get.status).toBe(405);
    const ok = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: TOKEN_MAC }),
      env,
      {},
    );
    expect(ok.headers.get("X-Robots-Tag")).toBe("noindex");
  });
});

describe("normalizePublishingSnapshot", () => {
  it("returns null for a non-object and for a non-array stages field", () => {
    expect(normalizePublishingSnapshot(null)).toBeNull();
    expect(normalizePublishingSnapshot([])).toBeNull();
    expect(normalizePublishingSnapshot({ ...validSnapshot(), stages: "nope" })).toBeNull();
  });

  it("returns null for a count that is not a non-negative integer", () => {
    const snap = validSnapshot();
    snap.platforms[0].sent_today = -1;
    expect(normalizePublishingSnapshot(snap)).toBeNull();
  });
});

describe("GET /publishing", () => {
  it("requires sign-in: no session cookie redirects to /login", async () => {
    const res = await worker.fetch(getRequest("/publishing", { cookie: null }), makeEnv(), {});
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
  });

  it("405s for POST", async () => {
    const res = await worker.fetch(
      getRequest("/publishing", { method: "POST" }),
      makeEnv(),
      {},
    );
    expect(res.status).toBe(405);
  });

  it("shows the empty-state message when nothing has been pushed yet", async () => {
    const res = await worker.fetch(getRequest("/publishing"), makeEnv(), {});
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const html = await res.text();
    expect(html).toContain("No publishing snapshot has been pushed yet");
    expect(html).toContain("How the publishing pipeline works");
  });

  it("treats an unreadable stored value as nothing pushed yet", async () => {
    const env = makeEnv({ STATUS: createMockKV({ [PUBLISHING_KEY]: "{not json" }) });
    const html = await (await worker.fetch(getRequest("/publishing"), env, {})).text();
    expect(html).toContain("No publishing snapshot has been pushed yet");
  });

  it("renders the stored stages, the platform table with its cap, and the over-cap flag", async () => {
    const env = makeEnv();
    await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: TOKEN_MAC }),
      env,
      {},
    );
    const html = await (await worker.fetch(getRequest("/publishing"), env, {})).text();
    for (const name of STAGE_NAMES) expect(html).toContain(name);
    expect(html).toMatch(/<td data-label="Platform">LinkedIn<\/td>/);
    expect(html).toMatch(/6 of 1/);
    expect(html).toContain("over cap");
    expect(html).toContain("Disconnected in Buffer");
    expect(html).not.toContain("No publishing snapshot has been pushed yet");
  });

  it("escapes stored text, so a stage name cannot inject markup", async () => {
    const snap = validSnapshot();
    snap.stages[0].name = '<script>alert("x")</script>';
    const env = makeEnv({
      STATUS: createMockKV({
        [PUBLISHING_KEY]: JSON.stringify({ ...snap, received_at: "2026-11-28T17:00:01Z" }),
      }),
    });
    const html = await (await worker.fetch(getRequest("/publishing"), env, {})).text();
    expect(html).not.toContain("<script>alert");
    expect(html).toContain("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;");
  });

  it("carries the phone viewport meta and the table-scroll wrapper", async () => {
    const html = await (await worker.fetch(getRequest("/publishing"), makeEnv(), {})).text();
    expect(html).toContain('<meta name="viewport" content="width=device-width, initial-scale=1">');
    expect(html).toContain("table-scroll");
  });

  it("marks only Publishing as the current nav tab", async () => {
    const html = await (await worker.fetch(getRequest("/publishing"), makeEnv(), {})).text();
    const marked = [...html.matchAll(/<a[^>]*aria-current="page"[^>]*>([^<]+)<\/a>/g)].map((m) => m[1]);
    expect(marked).toEqual(["Publishing"]);
    expect(html).toContain('<a href="/publishing"');
  });
});
