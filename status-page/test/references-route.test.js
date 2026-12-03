// GET /references (issue #887): the static References tab — route, auth, link and nav wiring.
// Same shape as jobs-route.test.js. Expected values are hand-written.

import { describe, it, expect, beforeEach } from "vitest";
import worker, { __resetRateLimiter } from "../src/index.js";
import { createMockKV } from "./mock-kv.js";
import { makeEnv, getRequest } from "./fixtures.js";

const ARTIFACT_URL = "https://claude.ai/artifact/7nbu818YR4HuTiHuXXHyvK";

beforeEach(() => {
  __resetRateLimiter();
});

const getReferences = async (env = makeEnv()) =>
  worker.fetch(getRequest("/references"), env, {});

describe("GET /references — route", () => {
  it("returns 200 text/html with noindex when signed in", async () => {
    const res = await getReferences();
    expect(res.status).toBe(200);
    expect(res.headers.get("Content-Type")).toMatch(/text\/html/);
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(await res.text()).toContain("<h1>References</h1>");
  });

  it("lists exactly one content link: Pipeline Tick Flow, in a new tab", async () => {
    const html = await (await getReferences()).text();
    const body = html.replace(/<nav>[\s\S]*?<\/nav>/, "");
    expect(body.match(/<a\s[\s\S]*?<\/a>/g)).toEqual([
      `<a href="${ARTIFACT_URL}" target="_blank" rel="noopener noreferrer">Pipeline Tick Flow</a>`,
    ]);
  });

  it("is static: no script, no auto-refresh, no KV read or write", async () => {
    const kv = createMockKV();
    const res = await getReferences(makeEnv({ STATUS: kv }));
    expect(res.status).toBe(200);
    const html = await res.text();
    expect(html).not.toContain("<script");
    expect(html).not.toContain('http-equiv="refresh"');
    expect(kv._calls().get).toBe(0);
    expect(kv._calls().put).toBe(0);
  });

  it("no session cookie redirects (302) to /login, carrying noindex and not the link", async () => {
    const res = await worker.fetch(
      getRequest("/references", { cookie: null }),
      makeEnv(),
      {},
    );
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
    expect(await res.text()).not.toContain(ARTIFACT_URL);
  });

  it("POST /references -> 405 with noindex", async () => {
    const res = await worker.fetch(
      getRequest("/references", { method: "POST" }),
      makeEnv(),
      {},
    );
    expect(res.status).toBe(405);
    expect(res.headers.get("X-Robots-Tag")).toBe("noindex");
  });
});
