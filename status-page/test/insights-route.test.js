// POST /insights/push and GET /insights — the Insights tab. Push reuses /publishing/push's bearer
// auth (TOKEN_MAC/TOKEN_VM) and rate limiter; the page uses the session gate of /learnings.
// Expected values are hand-written from the ticket, never read back from the code under test.

import { describe, it, expect, beforeEach } from "vitest";
import worker, { __resetRateLimiter } from "../src/index.js";
import { normalizeInsightsSnapshot, isSafeCitationUrl } from "../src/insights.js";
import { createMockKV } from "./mock-kv.js";
import {
  makeEnv,
  getRequest,
  validSessionCookie,
  TOKEN_MAC,
  TOKEN_VM,
} from "./fixtures.js";

const INSIGHTS_KEY = "insights:snapshot";

beforeEach(() => {
  __resetRateLimiter();
});

function validItem(overrides = {}) {
  return {
    id: "6f1c2a9e-0000-4000-8000-000000000001",
    title: "Winter dry air and office plants",
    kind: "internal",
    status: "needs_review",
    created_at: "2026-11-27T10:00:00+00:00",
    body_md: "Plants show brown tips when indoor humidity drops below 30 percent.",
    citations: [
      "Jiang et al. 2024",
      { title: "Health Canada office IAQ guidance", url: "https://www.canada.ca/example" },
    ],
    ...overrides,
  };
}

function validSnapshot(overrides = {}) {
  return {
    generated_at: "2026-11-28T17:00:00Z",
    items: [validItem()],
    ...overrides,
  };
}

function pushRequest({
  body,
  token = TOKEN_MAC,
  ip = "203.0.113.30",
  headers = {},
  cookie = null,
} = {}) {
  const h = new Headers({
    "CF-Connecting-IP": ip,
    "Content-Type": "application/json",
    ...headers,
  });
  if (token !== null) h.set("Authorization", `Bearer ${token}`);
  if (cookie) h.set("Cookie", `session=${cookie}`);
  return new Request("https://status.example.workers.dev/insights/push", {
    method: "POST",
    headers: h,
    body,
  });
}

describe("POST /insights/push — auth", () => {
  it("401s with no Authorization header, and writes nothing", async () => {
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

  it("a session cookie alone (no bearer token) cannot push", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({
        body: JSON.stringify(validSnapshot()),
        token: null,
        cookie: validSessionCookie(),
      }),
      env,
      {},
    );
    expect(res.status).toBe(401);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("accepts the VM token as well as the Mac token", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()), token: TOKEN_VM }),
      env,
      {},
    );
    expect(res.status).toBe(204);
  });

  it("405s on GET", async () => {
    const res = await worker.fetch(getRequest("/insights/push"), makeEnv(), {});
    expect(res.status).toBe(405);
  });
});

describe("POST /insights/push — body", () => {
  it("400s on bad JSON and writes nothing", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: "{not json" }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("400s when items is missing", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify({ generated_at: "2026-11-28T17:00:00Z" }) }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("400s on an unknown item status", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({
        body: JSON.stringify(validSnapshot({ items: [validItem({ status: "live" })] })),
      }),
      env,
      {},
    );
    expect(res.status).toBe(400);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("413s over the cap", async () => {
    const env = makeEnv();
    const huge = "x".repeat(520 * 1024);
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot({ items: [validItem({ body_md: huge })] })) }),
      env,
      {},
    );
    expect(res.status).toBe(413);
    expect(env.STATUS._calls().put).toBe(0);
  });

  it("204s and stores the snapshot with a received_at stamp", async () => {
    const env = makeEnv();
    const res = await worker.fetch(
      pushRequest({ body: JSON.stringify(validSnapshot()) }),
      env,
      {},
    );
    expect(res.status).toBe(204);
    const stored = JSON.parse(env.STATUS._dump()[INSIGHTS_KEY]);
    expect(stored.generated_at).toBe("2026-11-28T17:00:00Z");
    expect(stored.items).toHaveLength(1);
    expect(stored.items[0].title).toBe("Winter dry air and office plants");
    expect(typeof stored.received_at).toBe("string");
  });

  it("an identical item list re-pushed does not write KV again", async () => {
    const env = makeEnv();
    await worker.fetch(pushRequest({ body: JSON.stringify(validSnapshot()) }), env, {});
    const res = await worker.fetch(
      pushRequest({
        body: JSON.stringify(validSnapshot({ generated_at: "2026-11-28T18:00:00Z" })),
      }),
      env,
      {},
    );
    expect(res.status).toBe(204);
    expect(env.STATUS._calls().put).toBe(1);
  });

  it("a changed item list replaces the stored snapshot (no merge)", async () => {
    const env = makeEnv();
    await worker.fetch(pushRequest({ body: JSON.stringify(validSnapshot()) }), env, {});
    await worker.fetch(
      pushRequest({
        body: JSON.stringify({
          generated_at: "2026-11-28T19:00:00Z",
          items: [validItem({ id: "6f1c2a9e-0000-4000-8000-000000000002", title: "Light readings" })],
        }),
      }),
      env,
      {},
    );
    const stored = JSON.parse(env.STATUS._dump()[INSIGHTS_KEY]);
    expect(stored.items.map((i) => i.title)).toEqual(["Light readings"]);
    expect(env.STATUS._calls().put).toBe(2);
  });
});

describe("GET /insights — session gate and rendering", () => {
  it("302s to /login with no session", async () => {
    const res = await worker.fetch(getRequest("/insights", { cookie: null }), makeEnv(), {});
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
  });

  it("shows the empty state when nothing has been pushed", async () => {
    const res = await worker.fetch(getRequest("/insights"), makeEnv(), {});
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const html = await res.text();
    expect(html).toContain("No insights have been generated yet");
    expect(html).toContain('name="viewport"');
  });

  it("shows the empty state when the pushed list is empty", async () => {
    const env = makeEnv({
      STATUS: createMockKV({
        [INSIGHTS_KEY]: JSON.stringify({ generated_at: "2026-11-28T17:00:00Z", items: [], received_at: "2026-11-28T17:01:00Z" }),
      }),
    });
    const html = await (await worker.fetch(getRequest("/insights"), env, {})).text();
    expect(html).toContain("No insights have been generated yet");
  });

  it("renders title, kind, status, created date, body and citations", async () => {
    const env = makeEnv({
      STATUS: createMockKV({
        [INSIGHTS_KEY]: JSON.stringify({
          generated_at: "2026-11-28T17:00:00Z",
          items: [validItem()],
          received_at: "2026-11-28T17:01:00Z",
        }),
      }),
    });
    const html = await (await worker.fetch(getRequest("/insights"), env, {})).text();
    expect(html).toContain("<h2>Winter dry air and office plants</h2>");
    expect(html).toContain("Internal");
    expect(html).toContain("Needs review");
    expect(html).toContain("created Fri 27 Nov");
    expect(html).toContain("Plants show brown tips when indoor humidity drops below 30 percent.");
    expect(html).toContain("Jiang et al. 2024");
    expect(html).toMatch(/<a href="https:\/\/www\.canada\.ca\/example"[^>]*>Health Canada office IAQ guidance<\/a>/);
  });

  it("escapes a script title and does not link a javascript: citation", async () => {
    const env = makeEnv({
      STATUS: createMockKV({
        [INSIGHTS_KEY]: JSON.stringify({
          generated_at: "2026-11-28T17:00:00Z",
          items: [
            validItem({
              title: '<script>alert("x")</script>',
              citations: [{ title: "click me", url: "javascript:alert(1)" }],
            }),
          ],
          received_at: "2026-11-28T17:01:00Z",
        }),
      }),
    });
    const html = await (await worker.fetch(getRequest("/insights"), env, {})).text();
    expect(html).not.toContain("<script>alert");
    expect(html).toContain("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;");
    expect(html).not.toContain('href="javascript:');
    expect(html).toContain("click me");
  });

  it("nav has one Insights entry, pointing at the queue, marked current on /insights", async () => {
    const html = await (await worker.fetch(getRequest("/insights"), makeEnv(), {})).text();
    expect(html).toMatch(/<a href="\/insights\/queue" aria-current="page">Insights<\/a>/);
    expect(html).not.toContain("Insights queue");
  });
});

describe("normalizeInsightsSnapshot / isSafeCitationUrl", () => {
  it("drops unknown extra fields and keeps the rendered ones", () => {
    const out = normalizeInsightsSnapshot(
      validSnapshot({ items: [validItem({ secret_field: "nope" })] }),
    );
    expect(out.items[0]).not.toHaveProperty("secret_field");
    expect(out.items[0].citations[0]).toEqual({ title: "Jiang et al. 2024", url: null });
  });

  it("rejects a citation that is neither a string nor an object with title or url", () => {
    expect(normalizeInsightsSnapshot(validSnapshot({ items: [validItem({ citations: [42] })] }))).toBeNull();
    expect(normalizeInsightsSnapshot(validSnapshot({ items: [validItem({ citations: [{}] })] }))).toBeNull();
  });

  it("accepts only http(s) citation URLs as links", () => {
    expect(isSafeCitationUrl("https://example.com/a")).toBe(true);
    expect(isSafeCitationUrl("http://example.com")).toBe(true);
    expect(isSafeCitationUrl("javascript:alert(1)")).toBe(false);
    expect(isSafeCitationUrl("data:text/html,x")).toBe(false);
    expect(isSafeCitationUrl("/relative")).toBe(false);
    expect(isSafeCitationUrl(null)).toBe(false);
  });
});
