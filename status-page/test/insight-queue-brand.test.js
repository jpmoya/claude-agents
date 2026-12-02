// Issue #874: per-brand insight queues. Every queue route takes an optional brand (`?brand=<b>` on the
// GETs and bearer POSTs, a hidden `brand` form field on the session decide form). Absent or `benjis`
// maps to the original keys (insights:queue:items / insights:queue:state) and behaves exactly as
// before; any other brand gets insights:queue:<b>:items / insights:queue:<b>:state, with no bundled
// seed. A brand that fails ^[a-z0-9][a-z0-9-]{0,31}$ is a 400 `bad brand` with no KV write.
// Expected values come from the ticket, not from src/.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import worker, { __resetRateLimiter } from "../src/index.js";
import { makeEnv, validSessionCookie, TOKEN_MAC, ALLOWED_EMAIL } from "./fixtures.js";
import { createMockKV } from "./mock-kv.js";
import {
  INSIGHT_QUEUE_ITEMS_KEY,
  INSIGHT_QUEUE_STATE_KEY,
  DEFAULT_INSIGHT_BRAND,
  resolveInsightBrand,
  insightQueueKeys,
} from "../src/insight-queue.js";
import { SEED_INSIGHT_QUEUE } from "../src/insight-seed.js";
import { renderInsightQueuePage } from "../src/insight-queue-render.js";

const BASE = "https://status.example.workers.dev";
const IP = "203.0.113.10";
const FS = "field-services";
const FS_ITEMS = "insights:queue:field-services:items";
const FS_STATE = "insights:queue:field-services:state";
const SLACK = "https://hooks.example.test/status-page";
const RELEASE = "abc1234def5678";

beforeEach(() => {
  __resetRateLimiter();
});

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function insight(id, rank, overrides = {}) {
  return {
    id,
    rank,
    title: `Topic ${id}`,
    question: `Question for ${id}?`,
    takeaway: `Takeaway for ${id}.`,
    evidence: [`Evidence A for ${id}`],
    angle: `Angle for ${id}`,
    ...overrides,
  };
}

// Today's real shape: an items snapshot with received_at, and a state record holding approve
// (with order), skip and a reordered pair.
const BENJIS_ITEMS_RAW = JSON.stringify({
  generated_at: "2026-11-23T00:00:00Z",
  insights: [
    insight("seed-01-winter-dry-air", 1),
    insight("seed-02-do-plants-clean-air", 2),
    insight("seed-03-measuring-light", 3),
    insight("seed-04-desk-plants", 4),
  ],
  received_at: "2026-11-28T17:00:00.000Z",
});
const BENJIS_STATE_RAW = JSON.stringify({
  "seed-01-winter-dry-air": {
    status: "approved",
    order: 2,
    decided_at: "2026-11-29T10:00:00.000Z",
    decided_by: "jp@example.com",
  },
  "seed-02-do-plants-clean-air": {
    status: "approved",
    order: 1,
    decided_at: "2026-11-29T10:05:00.000Z",
    decided_by: "jp@example.com",
  },
  "seed-03-measuring-light": {
    status: "skipped",
    order: null,
    decided_at: "2026-11-29T10:06:00.000Z",
    decided_by: "jp@example.com",
  },
});

const FS_PUSH = {
  generated_at: "2026-12-01T00:00:00Z",
  insights: [insight("fs-01-hvac-filters", 1), insight("fs-02-roof-drains", 2)],
};

function benjisEnv(extra = {}) {
  return makeEnv({
    STATUS: createMockKV({
      [INSIGHT_QUEUE_ITEMS_KEY]: BENJIS_ITEMS_RAW,
      [INSIGHT_QUEUE_STATE_KEY]: BENJIS_STATE_RAW,
    }),
    ...extra,
  });
}

function bearer(path, { method = "GET", body, token = TOKEN_MAC } = {}) {
  const headers = new Headers({ "CF-Connecting-IP": IP });
  if (token !== null) headers.set("Authorization", `Bearer ${token}`);
  let payload;
  if (body !== undefined) {
    headers.set("Content-Type", "application/json");
    payload = typeof body === "string" ? body : JSON.stringify(body);
  }
  return new Request(`${BASE}${path}`, { method, headers, body: payload });
}

function page(path, { cookie = validSessionCookie() } = {}) {
  const headers = { "CF-Connecting-IP": IP };
  if (cookie) headers.Cookie = `session=${cookie}`;
  return new Request(`${BASE}${path}`, { method: "GET", headers });
}

function form(path, fields, { cookie = validSessionCookie() } = {}) {
  const headers = {
    "CF-Connecting-IP": IP,
    "Content-Type": "application/x-www-form-urlencoded",
  };
  if (cookie) headers.Cookie = `session=${cookie}`;
  return new Request(`${BASE}${path}`, {
    method: "POST",
    headers,
    body: new URLSearchParams(fields).toString(),
  });
}

const call = (req, env) => worker.fetch(req, env, {});

async function snapshotResponse(res) {
  return {
    status: res.status,
    headers: [...res.headers.entries()],
    body: await res.text(),
  };
}

function slackStub() {
  const fetchMock = vi.fn(async () => new Response(null, { status: 200 }));
  vi.stubGlobal("fetch", fetchMock);
  return fetchMock;
}

function slackTexts(fetchMock) {
  return fetchMock.mock.calls.map(([, init]) => JSON.parse(init.body).text);
}

describe("brand helpers (src/insight-queue.js)", () => {
  it("defaults to benjis", () => {
    expect(DEFAULT_INSIGHT_BRAND).toBe("benjis");
    expect(resolveInsightBrand(null)).toBe("benjis");
    expect(resolveInsightBrand(undefined)).toBe("benjis");
  });

  it("accepts lower-case letters, digits and inner hyphens, up to 32 characters", () => {
    expect(resolveInsightBrand("benjis")).toBe("benjis");
    expect(resolveInsightBrand("field-services")).toBe("field-services");
    expect(resolveInsightBrand("9lives")).toBe("9lives");
    expect(resolveInsightBrand("a".repeat(32))).toBe("a".repeat(32));
  });

  it("rejects anything outside the pattern", () => {
    for (const bad of ["", "../x", "BENJIS", "a".repeat(33), "a".repeat(40), "-lead", "a b", "a_b", "a:b", "é"]) {
      expect(resolveInsightBrand(bad), bad).toBeNull();
    }
  });

  it("maps benjis to the original keys and any other brand to its own pair", () => {
    expect(insightQueueKeys("benjis")).toEqual({
      items: "insights:queue:items",
      state: "insights:queue:state",
    });
    expect(insightQueueKeys(FS)).toEqual({ items: FS_ITEMS, state: FS_STATE });
  });
});

describe("benjis: no brand and ?brand=benjis give the same response as before", () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-12-02T12:00:00.000Z"));
  });

  async function twin(makeReq, plain, branded) {
    const a = benjisEnv();
    const b = benjisEnv();
    const resA = await snapshotResponse(await call(makeReq(plain), a));
    __resetRateLimiter();
    const resB = await snapshotResponse(await call(makeReq(branded), b));
    expect(resB).toEqual(resA);
    expect(b.STATUS._dump()).toEqual(a.STATUS._dump());
    return { resA, envA: a };
  }

  it("GET /insights/queue", async () => {
    const { resA, envA } = await twin(page, "/insights/queue", "/insights/queue?brand=benjis");
    expect(resA.status).toBe(200);
    expect(resA.body).toContain("<h1>Insights queue</h1>");
    expect(resA.body).not.toContain('name="brand"');
    expect(envA.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY]).toBe(BENJIS_STATE_RAW);
  });

  it("GET /insights/queue/next", async () => {
    const { resA } = await twin(
      (p) => bearer(p),
      "/insights/queue/next",
      "/insights/queue/next?brand=benjis",
    );
    expect(resA.status).toBe(200);
    expect(JSON.parse(resA.body).id).toBe("seed-02-do-plants-clean-air");
  });

  it("POST /insights/queue/push", async () => {
    const body = {
      generated_at: "2026-12-01T00:00:00Z",
      insights: [insight("seed-01-winter-dry-air", 1, { title: "Retitled" })],
    };
    const { resA, envA } = await twin(
      (p) => bearer(p, { method: "POST", body }),
      "/insights/queue/push",
      "/insights/queue/push?brand=benjis",
    );
    expect(resA.status).toBe(204);
    expect(JSON.parse(envA.STATUS._dump()[INSIGHT_QUEUE_ITEMS_KEY]).insights[0].title).toBe("Retitled");
    expect(envA.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY]).toBe(BENJIS_STATE_RAW);
  });

  it("POST /insights/queue/written", async () => {
    const { resA, envA } = await twin(
      (p) => bearer(p, { method: "POST", body: { id: "seed-02-do-plants-clean-air" } }),
      "/insights/queue/written",
      "/insights/queue/written?brand=benjis",
    );
    expect(resA.status).toBe(204);
    expect(JSON.parse(envA.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY])["seed-02-do-plants-clean-air"].status).toBe(
      "written",
    );
  });

  it("POST /insights/queue/decide (no brand field vs brand=benjis)", async () => {
    const fields = { id: "seed-04-desk-plants", action: "approve" };
    const { resA, envA } = await twin(
      (f) => form("/insights/queue/decide", f),
      fields,
      { ...fields, brand: "benjis" },
    );
    expect(resA.status).toBe(303);
    expect(new Map(resA.headers).get("location")).toBe("/insights/queue");
    const entry = JSON.parse(envA.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY])["seed-04-desk-plants"];
    expect(entry).toEqual({
      status: "approved",
      order: 3,
      decided_at: "2026-12-02T12:00:00.000Z",
      decided_by: ALLOWED_EMAIL,
    });
  });

  it("an empty KV is still seeded from the bundled list under the original key", async () => {
    const a = makeEnv();
    const b = makeEnv();
    const resA = await snapshotResponse(await call(page("/insights/queue"), a));
    const resB = await snapshotResponse(await call(page("/insights/queue?brand=benjis"), b));
    expect(resB).toEqual(resA);
    expect(Object.keys(b.STATUS._dump())).toEqual([INSIGHT_QUEUE_ITEMS_KEY]);
    expect(b.STATUS._dump()).toEqual(a.STATUS._dump());
  });
});

describe("field-services: its own keys, benjis untouched", () => {
  async function pushFs(env, body = FS_PUSH) {
    return call(bearer(`/insights/queue/push?brand=${FS}`, { method: "POST", body }), env);
  }

  it("push writes only insights:queue:field-services:items; the benjis keys are byte-identical", async () => {
    const env = benjisEnv();
    const before = env.STATUS._dump();
    const res = await pushFs(env);
    expect(res.status).toBe(204);
    const after = env.STATUS._dump();
    expect(after[INSIGHT_QUEUE_ITEMS_KEY]).toBe(before[INSIGHT_QUEUE_ITEMS_KEY]);
    expect(after[INSIGHT_QUEUE_STATE_KEY]).toBe(before[INSIGHT_QUEUE_STATE_KEY]);
    expect(Object.keys(after).sort()).toEqual([FS_ITEMS, INSIGHT_QUEUE_ITEMS_KEY, INSIGHT_QUEUE_STATE_KEY].sort());
    expect(JSON.parse(after[FS_ITEMS]).insights.map((i) => i.id)).toEqual([
      "fs-01-hvac-filters",
      "fs-02-roof-drains",
    ]);
    expect(env.STATUS._calls().put).toBe(1);
  });

  it("decide changes only the field-services state key and redirects back to that brand's page", async () => {
    const env = benjisEnv();
    await pushFs(env);
    const before = env.STATUS._dump();
    const res = await call(
      form("/insights/queue/decide", { id: "fs-02-roof-drains", action: "approve", brand: FS }),
      env,
    );
    expect(res.status).toBe(303);
    expect(res.headers.get("Location")).toBe("/insights/queue?brand=field-services");
    const after = env.STATUS._dump();
    const changed = Object.keys(after).filter((k) => after[k] !== before[k]);
    expect(changed).toEqual([FS_STATE]);
    const entry = JSON.parse(after[FS_STATE])["fs-02-roof-drains"];
    expect(entry.status).toBe("approved");
    expect(entry.order).toBe(1);
    expect(entry.decided_by).toBe(ALLOWED_EMAIL);
  });

  it("decide for field-services cannot see benjis ids (404) and benjis cannot see field-services ids", async () => {
    const env = benjisEnv();
    await pushFs(env);
    const fsSide = await call(
      form("/insights/queue/decide", { id: "seed-04-desk-plants", action: "approve", brand: FS }),
      env,
    );
    expect(fsSide.status).toBe(404);
    const benjisSide = await call(
      form("/insights/queue/decide", { id: "fs-01-hvac-filters", action: "approve" }),
      env,
    );
    expect(benjisSide.status).toBe(404);
  });

  it("next and written use the field-services queue only", async () => {
    const env = benjisEnv();
    await pushFs(env);
    await call(form("/insights/queue/decide", { id: "fs-01-hvac-filters", action: "approve", brand: FS }), env);

    const nextRes = await call(bearer(`/insights/queue/next?brand=${FS}`), env);
    expect(nextRes.status).toBe(200);
    expect((await nextRes.json()).id).toBe("fs-01-hvac-filters");

    const benjisBefore = env.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY];
    const writtenRes = await call(
      bearer(`/insights/queue/written?brand=${FS}`, { method: "POST", body: { id: "fs-01-hvac-filters" } }),
      env,
    );
    expect(writtenRes.status).toBe(204);
    expect(JSON.parse(env.STATUS._dump()[FS_STATE])["fs-01-hvac-filters"].status).toBe("written");
    expect(env.STATUS._dump()[INSIGHT_QUEUE_STATE_KEY]).toBe(benjisBefore);
    expect((await call(bearer(`/insights/queue/next?brand=${FS}`), env)).status).toBe(204);

    const benjisNext = await call(bearer("/insights/queue/next"), env);
    expect((await benjisNext.json()).id).toBe("seed-02-do-plants-clean-air");
  });

  it("the page names the brand in the heading and carries it in every decide form", async () => {
    const env = benjisEnv();
    await pushFs(env);
    await call(form("/insights/queue/decide", { id: "fs-01-hvac-filters", action: "approve", brand: FS }), env);
    const res = await call(page(`/insights/queue?brand=${FS}`), env);
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const html = await res.text();
    expect(html).toMatch(/<h1>[^<]*field-services[^<]*<\/h1>/);
    expect(html).toContain("Topic fs-02-roof-drains");
    expect(html).not.toContain("Topic seed-04-desk-plants");
    const forms = html.match(/<form [^>]*action="\/insights\/queue\/decide"/g) ?? [];
    const brandInputs = html.match(/<input type="hidden" name="brand" value="field-services">/g) ?? [];
    expect(forms.length).toBeGreaterThan(0);
    expect(brandInputs.length).toBe(forms.length);
  });

  it("adds no tab, link or navigation to the brand page", async () => {
    const env = benjisEnv();
    const html = await (await call(page("/insights/queue"), env)).text();
    expect(html).not.toContain("brand=");
    expect(html).not.toContain("field-services");
  });
});

describe("brand-neutral copy on another brand's page", () => {
  const EMPTY_VIEW = { pending: [], approved: [], skipped: [] };

  it("the empty state for another brand does not claim the bundled seed fills it", () => {
    const html = renderInsightQueuePage(EMPTY_VIEW, { totalItems: 0, brand: FS });
    expect(html).toContain("No insights are queued yet");
    expect(html).not.toContain("seed-insights.md");
    expect(html).toContain("push-insight-queue.sh --brand field-services");
  });

  it("the benjis empty state is unchanged", () => {
    const html = renderInsightQueuePage(EMPTY_VIEW, { totalItems: 0 });
    expect(html).toContain(
      "No insights are queued yet. The seed push (skills/orchestrate/push-insight-queue.sh) fills this list from the content engine's seed-insights.md.",
    );
    expect(renderInsightQueuePage(EMPTY_VIEW, { totalItems: 0, brand: "benjis" })).toBe(html);
  });

  it("another brand's pending cards label the angle without the benjis brand word", async () => {
    const env = makeEnv();
    await call(bearer(`/insights/queue/push?brand=${FS}`, { method: "POST", body: FS_PUSH }), env);
    const html = await (await call(page(`/insights/queue?brand=${FS}`), env)).text();
    expect(html).toContain('<p class="queue-label">Angle</p>');
    expect(html).not.toMatch(/benji/i);
  });

  it("benjis pending cards keep \"Benji's angle\"", async () => {
    const html = await (await call(page("/insights/queue"), benjisEnv())).text();
    expect(html).toContain(`<p class="queue-label">Benji's angle</p>`);
  });
});

describe("the bundled seed applies to benjis only", () => {
  it("an unpushed brand shows the empty queue, /next is 204, and nothing is written", async () => {
    const env = makeEnv();
    const res = await call(page(`/insights/queue?brand=${FS}`), env);
    expect(res.status).toBe(200);
    expect(await res.text()).toContain("No insights are queued yet");
    expect((await call(bearer(`/insights/queue/next?brand=${FS}`), env)).status).toBe(204);
    expect(env.STATUS._calls().put).toBe(0);
    expect(env.STATUS._dump()).toEqual({});
  });

  it("a stored brand item missing its question is not backfilled from the benjis seed", async () => {
    const seedItem = SEED_INSIGHT_QUEUE.insights[0];
    const { question, takeaway, ...withoutText } = seedItem;
    const env = makeEnv({
      STATUS: createMockKV({
        [FS_ITEMS]: JSON.stringify({
          generated_at: "2026-12-01T00:00:00Z",
          insights: [withoutText],
          received_at: "2026-12-01T00:00:00.000Z",
        }),
      }),
    });
    const html = await (await call(page(`/insights/queue?brand=${FS}`), env)).text();
    expect(html).toContain("No insights are queued yet");
    expect(html).not.toContain(seedItem.question.slice(0, 30));
  });
});

describe("brand validation", () => {
  const BAD = ["../x", "BENJIS", "", "a".repeat(40)];

  async function expectBadBrand(res, env) {
    expect(res.status).toBe(400);
    expect(await res.text()).toBe("bad brand");
    expect(env.STATUS._calls().put).toBe(0);
  }

  for (const bad of BAD) {
    const q = `brand=${encodeURIComponent(bad)}`;
    const label = JSON.stringify(bad);

    it(`GET /insights/queue?${label} is 400 with no KV write`, async () => {
      const env = makeEnv();
      await expectBadBrand(await call(page(`/insights/queue?${q}`), env), env);
    });

    it(`GET /insights/queue/next?${label} is 400 with no KV write`, async () => {
      const env = makeEnv();
      await expectBadBrand(await call(bearer(`/insights/queue/next?${q}`), env), env);
    });

    it(`POST /insights/queue/push?${label} is 400 with no KV write`, async () => {
      const env = makeEnv();
      await expectBadBrand(
        await call(bearer(`/insights/queue/push?${q}`, { method: "POST", body: FS_PUSH }), env),
        env,
      );
    });

    it(`POST /insights/queue/written?${label} is 400 with no KV write`, async () => {
      const env = benjisEnv();
      await expectBadBrand(
        await call(
          bearer(`/insights/queue/written?${q}`, { method: "POST", body: { id: "seed-02-do-plants-clean-air" } }),
          env,
        ),
        env,
      );
    });

    it(`POST /insights/queue/decide with brand field ${label} is 400 with no KV write`, async () => {
      const env = benjisEnv();
      await expectBadBrand(
        await call(form("/insights/queue/decide", { id: "seed-04-desk-plants", action: "approve", brand: bad }), env),
        env,
      );
    });
  }

  it("a 32-character brand is accepted and a 33-character one is not", async () => {
    const env = makeEnv();
    expect((await call(bearer(`/insights/queue/next?brand=${"a".repeat(32)}`), env)).status).toBe(204);
    await expectBadBrand(await call(bearer(`/insights/queue/next?brand=${"a".repeat(33)}`), env), env);
  });

  it("a repeated brand parameter is rejected", async () => {
    const env = makeEnv();
    await expectBadBrand(await call(bearer(`/insights/queue/next?brand=benjis&brand=${FS}`), env), env);
  });

  it("auth is checked before the brand: no token is 401, no session is a login redirect", async () => {
    const env = makeEnv();
    expect((await call(bearer("/insights/queue/next?brand=BENJIS", { token: null }), env)).status).toBe(401);
    const res = await call(page("/insights/queue?brand=BENJIS", { cookie: null }), env);
    expect(res.status).toBe(302);
    expect(res.headers.get("Location")).toBe("/login");
  });
});

describe("observability: errors on the brand path reach captureError with a brand tag", () => {
  function failingKV(initial, failKey, op) {
    const kv = createMockKV(initial);
    const inner = { get: kv.get, put: kv.put };
    kv[op] = async (key, ...rest) => {
      if (key === failKey) throw new Error(`KV ${op} failed for ${key}`);
      return inner[op](key, ...rest);
    };
    return kv;
  }

  it("a forced KV write failure on insights:queue:field-services:items yields one captured event with route and brand tags", async () => {
    const fetchMock = slackStub();
    const env = makeEnv({
      STATUS: failingKV({}, FS_ITEMS, "put"),
      SLACK_WEBHOOK_URL: SLACK,
      RELEASE,
      ENVIRONMENT: "production",
    });
    const res = await call(bearer(`/insights/queue/push?brand=${FS}`, { method: "POST", body: FS_PUSH }), env);
    expect(res.status).toBe(500);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(fetchMock.mock.calls[0][0]).toBe(SLACK);
    const [text] = slackTexts(fetchMock);
    expect(text).toContain("on /insights/queue/push");
    expect(text).toContain(`release ${RELEASE}`);
    expect(text).toContain("env production");
    expect(text).toContain("brand field-services");
    expect(text).not.toContain(TOKEN_MAC);
    expect(text).not.toContain(ALLOWED_EMAIL);
    expect(text).not.toContain("session=");
    expect(text).not.toContain("KV put failed");
  });

  it("a KV read failure on a brand key is captured once and answered with a 500", async () => {
    const fetchMock = slackStub();
    const env = makeEnv({
      STATUS: failingKV({}, FS_STATE, "get"),
      SLACK_WEBHOOK_URL: SLACK,
      RELEASE,
      ENVIRONMENT: "production",
    });
    const res = await call(bearer(`/insights/queue/next?brand=${FS}`), env);
    expect(res.status).toBe(500);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [text] = slackTexts(fetchMock);
    expect(text).toContain("on /insights/queue/next");
    expect(text).toContain("brand field-services");
  });

  it("a KV write failure on the decide path carries no session data", async () => {
    const env = benjisEnv({ SLACK_WEBHOOK_URL: SLACK, RELEASE, ENVIRONMENT: "production" });
    await call(bearer(`/insights/queue/push?brand=${FS}`, { method: "POST", body: FS_PUSH }), env);
    const fetchMock = slackStub();
    const kv = env.STATUS;
    const put = kv.put;
    kv.put = async (key, value) => {
      if (key === FS_STATE) throw new Error("boom");
      return put(key, value);
    };
    const cookie = validSessionCookie();
    const res = await call(
      form("/insights/queue/decide", { id: "fs-01-hvac-filters", action: "approve", brand: FS }, { cookie }),
      env,
    );
    expect(res.status).toBe(500);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [text] = slackTexts(fetchMock);
    expect(text).toContain("on /insights/queue/decide");
    expect(text).toContain("brand field-services");
    expect(text).not.toContain(cookie);
    expect(text).not.toContain(ALLOWED_EMAIL);
  });

  it("an invalid brand is captured with a fixed tag, never the raw value", async () => {
    const fetchMock = slackStub();
    const env = makeEnv({ SLACK_WEBHOOK_URL: SLACK, RELEASE, ENVIRONMENT: "production" });
    const res = await call(bearer("/insights/queue/next?brand=..%2Fsecret-path"), env);
    expect(res.status).toBe(400);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [text] = slackTexts(fetchMock);
    expect(text).toContain("on /insights/queue/next");
    expect(text).toContain("brand invalid");
    expect(text).not.toContain("secret-path");
    expect(text).not.toContain(TOKEN_MAC);
  });

  it("errors outside the insight queue keep the old Slack text (no brand)", async () => {
    const fetchMock = slackStub();
    const { captureError } = await import("../src/capture.js");
    await captureError(new TypeError("x"), { route: "/jobs", release: RELEASE, environment: "production" }, {
      SLACK_WEBHOOK_URL: SLACK,
    });
    expect(slackTexts(fetchMock)).toEqual([
      `status-page error: TypeError on /jobs (release ${RELEASE}, env production)`,
    ]);
  });
});
