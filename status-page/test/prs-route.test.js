// Pending PRs tab routes: POST /prs/push (bearer TOKEN_MAC/TOKEN_VM, same rate limiter as the other push
// routes; the snapshot replaces KV key prs:pending:items wholesale) and GET /prs (session-gated page).
// Same shape as ci-route.test.js / insight-queue-route.test.js. Expected values are hand-written.

import { describe, it, expect, beforeEach, vi } from "vitest";

vi.mock("../src/capture.js", () => ({ captureError: vi.fn(async () => {}) }));
vi.mock("../src/render.js", async (importOriginal) => {
  const orig = await importOriginal();
  return { ...orig, renderPendingPrsPage: vi.fn(orig.renderPendingPrsPage) };
});

import worker, { __resetRateLimiter } from "../src/index.js";
import * as render from "../src/render.js";
import { captureError } from "../src/capture.js";
import { createMockKV } from "./mock-kv.js";
import { makeEnv, getRequest, TOKEN_MAC, TOKEN_VM } from "./fixtures.js";

const BASE = "https://status.example.workers.dev";
const IP = "203.0.113.10";
const KEY = "prs:pending:items";

beforeEach(() => {
  __resetRateLimiter();
  vi.clearAllMocks();
});

function pr(repo, number, overrides = {}) {
  return {
    number,
    title: `PR ${number} in ${repo}`,
    url: `https://github.com/${repo}/pull/${number}`,
    author: "jpmoya",
    created_at: "2026-12-02T09:00:00Z",
    ci_status: "passing",
    review_state: "review_required",
    is_draft: false,
    ...overrides,
  };
}

const SNAPSHOT = {
  generated_at: "2026-12-03T10:00:00Z",
  repos: [
    { repo: "jpmoya/claude-agents", prs: [pr("jpmoya/claude-agents", 901)] },
    { repo: "Benjis-Plants/benjis-ops-tool", prs: [pr("Benjis-Plants/benjis-ops-tool", 3188)] },
  ],
};

function pushRequest(body, { token = TOKEN_MAC, ip = IP, method = "POST" } = {}) {
  const headers = new Headers({ "CF-Connecting-IP": ip, "Content-Type": "application/json" });
  if (token !== null) headers.set("Authorization", `Bearer ${token}`);
  return new Request(`${BASE}/prs/push`, {
    method,
    headers,
    body: method === "GET" ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
}

async function push(env, body = SNAPSHOT, opts = {}) {
  return worker.fetch(pushRequest(body, opts), env, {});
}

function stored(env) {
  const raw = env.STATUS._dump()[KEY];
  return raw === undefined ? undefined : JSON.parse(raw);
}

describe("POST /prs/push — auth", () => {
  it("no bearer token -> 401, nothing stored", async () => {
    const env = makeEnv();
    const res = await push(env, SNAPSHOT, { token: null });
    expect(res.status).toBe(401);
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(stored(env)).toBe(undefined);
  });

  it("a wrong token -> 401, nothing stored", async () => {
    const env = makeEnv();
    expect((await push(env, SNAPSHOT, { token: "not-the-token" })).status).toBe(401);
    expect(stored(env)).toBe(undefined);
  });

  it("an unconfigured secret never matches an empty token (fails closed)", async () => {
    const env = makeEnv({ TOKEN_MAC: "", TOKEN_VM: "" });
    expect((await push(env, SNAPSHOT, { token: "" })).status).toBe(401);
  });

  it.each([
    ["TOKEN_MAC", TOKEN_MAC],
    ["TOKEN_VM", TOKEN_VM],
  ])("%s -> 204", async (_label, token) => {
    const env = makeEnv();
    expect((await push(env, SNAPSHOT, { token })).status).toBe(204);
  });

  it("GET /prs/push -> 405", async () => {
    const res = await worker.fetch(pushRequest(null, { method: "GET" }), makeEnv(), {});
    expect(res.status).toBe(405);
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
  });

  it("is rate limited like the other push routes (61st request in a minute -> 429)", async () => {
    const env = makeEnv();
    for (let i = 0; i < 60; i++) expect((await push(env)).status).toBe(204);
    expect((await push(env)).status).toBe(429);
  });
});

describe("POST /prs/push — body", () => {
  it("stores the validated snapshot plus received_at under prs:pending:items", async () => {
    const env = makeEnv();
    const before = Date.now();
    expect((await push(env)).status).toBe(204);
    const value = stored(env);
    expect(value.generated_at).toBe("2026-12-03T10:00:00Z");
    expect(value.repos).toEqual(SNAPSHOT.repos);
    expect(Date.parse(value.received_at)).toBeGreaterThanOrEqual(before - 1000);
  });

  it("replaces the stored snapshot wholesale: a repo or PR missing from the new push is gone", async () => {
    const env = makeEnv();
    await push(env);
    const next = {
      generated_at: "2026-12-03T13:00:00Z",
      repos: [{ repo: "jpmoya/claude-agents", prs: [pr("jpmoya/claude-agents", 902)] }],
    };
    expect((await push(env, next)).status).toBe(204);
    const value = stored(env);
    expect(value.repos).toEqual(next.repos);
    expect(JSON.stringify(value)).not.toContain("3188");
    expect(JSON.stringify(value)).not.toContain('"number":901');
  });

  it("an empty repo list is stored (nothing open is a real state)", async () => {
    const env = makeEnv();
    await push(env);
    expect((await push(env, { generated_at: "2026-12-03T13:00:00Z", repos: [] })).status).toBe(204);
    expect(stored(env).repos).toEqual([]);
  });

  it("drops what validation drops before storing (an unknown key, a PR from another repo)", async () => {
    const env = makeEnv();
    const body = {
      ...SNAPSHOT,
      token: "ghp_should_not_be_stored",
      repos: [
        {
          repo: "jpmoya/claude-agents",
          prs: [pr("jpmoya/claude-agents", 901), pr("someone/else", 5)],
        },
      ],
    };
    expect((await push(env, body)).status).toBe(204);
    const value = stored(env);
    expect(value.repos).toEqual([{ repo: "jpmoya/claude-agents", prs: [pr("jpmoya/claude-agents", 901)] }]);
    expect(JSON.stringify(value)).not.toContain("ghp_");
  });

  it.each([
    ["not JSON", "{not json"],
    ["a JSON array", "[]"],
    ["no generated_at", JSON.stringify({ repos: [] })],
    ["repos not an array", JSON.stringify({ generated_at: "2026-12-03T10:00:00Z", repos: {} })],
  ])("%s -> 400, the stored snapshot is untouched", async (_label, body) => {
    const env = makeEnv();
    await push(env);
    const before = env.STATUS._dump()[KEY];
    expect((await push(env, body)).status).toBe(400);
    expect(env.STATUS._dump()[KEY]).toBe(before);
  });

  it("a body over 256 KB -> 413, nothing stored", async () => {
    const env = makeEnv();
    const big = JSON.stringify({ ...SNAPSHOT, pad: "x".repeat(256 * 1024) });
    expect((await push(env, big)).status).toBe(413);
    expect(stored(env)).toBe(undefined);
  });

  it("a KV write failure -> 500, captured with release, environment and route tags only", async () => {
    const kv = createMockKV();
    kv.put = async () => {
      throw new Error("kv down");
    };
    const env = makeEnv({ STATUS: kv, RELEASE: "abc1234", ENVIRONMENT: "production" });
    const res = await push(env);
    expect(res.status).toBe(500);
    expect(captureError).toHaveBeenCalledTimes(1);
    expect(captureError.mock.calls[0][1]).toEqual({
      release: "abc1234",
      environment: "production",
      route: "/prs/push",
    });
  });
});

describe("GET /prs — page", () => {
  it("no session cookie -> 302 to /login, no PR data", async () => {
    const env = makeEnv();
    await push(env);
    const res = await worker.fetch(getRequest("/prs", { cookie: null }), env, {});
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(await res.text()).not.toContain("3188");
  });

  it("signed in: 200 HTML, no-store, renders the pushed PRs grouped by repo", async () => {
    const env = makeEnv();
    await push(env);
    const res = await worker.fetch(getRequest("/prs"), env, {});
    expect(res.status).toBe(200);
    expect(res.headers.get("Content-Type")).toMatch(/text\/html/);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    const html = await res.text();
    expect(html).toContain("<h1>Pending PRs</h1>");
    expect(html).toContain('>jpmoya/claude-agents</a>');
    expect(html).toContain('>Benjis-Plants/benjis-ops-tool</a>');
    expect(html).toContain('<a href="https://github.com/Benjis-Plants/benjis-ops-tool/pull/3188">#3188 ');
  });

  it("before the first push it renders the empty state", async () => {
    const res = await worker.fetch(getRequest("/prs"), makeEnv(), {});
    expect(res.status).toBe(200);
    expect(await res.text()).toContain("No pending-PR snapshot yet.");
  });

  it("a corrupt stored value renders the empty state, never a 500", async () => {
    const env = makeEnv({ STATUS: createMockKV({ [KEY]: "{not json" }) });
    const res = await worker.fetch(getRequest("/prs"), env, {});
    expect(res.status).toBe(200);
    expect(await res.text()).toContain("No pending-PR snapshot yet.");
  });

  it("POST /prs -> 405", async () => {
    const res = await worker.fetch(getRequest("/prs", { method: "POST" }), makeEnv(), {});
    expect(res.status).toBe(405);
  });

  it("a render failure -> 500 + noindex, captured with route /prs", async () => {
    render.renderPendingPrsPage.mockImplementationOnce(() => {
      throw new Error("boom");
    });
    const env = makeEnv({ RELEASE: "abc1234", ENVIRONMENT: "production" });
    const res = await worker.fetch(getRequest("/prs"), env, {});
    expect(res.status).toBe(500);
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(captureError).toHaveBeenCalledTimes(1);
    expect(captureError.mock.calls[0][1]).toEqual({
      release: "abc1234",
      environment: "production",
      route: "/prs",
    });
  });
});
