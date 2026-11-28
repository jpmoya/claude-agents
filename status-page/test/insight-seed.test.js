// The insight queue seed: src/insight-seed.js is generated from seed/seed-insights.md, and the Worker
// writes it into KV once when the queue has never been stored. Expected values are hand-written from
// the seed list (12 ranked topics), never read back from the code under test.

import { describe, it, expect } from "vitest";
import { readFileSync, existsSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { homedir } from "node:os";
import worker from "../src/index.js";
import { parseSeedInsights } from "../src/insight-seed-parse.js";
import { renderSeedModule, SEED_MD_PATH, SEED_MODULE_PATH } from "../src/insight-seed-module.js";
import { SEED_INSIGHT_QUEUE } from "../src/insight-seed.js";
import { createMockKV } from "./mock-kv.js";
import { makeEnv, getRequest } from "./fixtures.js";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const ITEMS_KEY = "insights:queue:items";
const STATE_KEY = "insights:queue:state";

describe("seed list parsing", () => {
  it("yields the 12 ranked topics, in rank order, with the hand-checked ids and questions", () => {
    const { insights } = parseSeedInsights(readFileSync(join(root, SEED_MD_PATH), "utf-8"));
    expect(insights).toHaveLength(12);
    expect(insights.map((i) => i.rank)).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
    expect(insights[0].id).toBe("seed-01-winter-heating-dry-air-and-office-plants");
    expect(insights[0].question).toBe(
      "Why do our office plants get brown tips every winter, and is the air too dry for staff too?",
    );
    expect(insights[5].question).toBeNull();
    expect(insights[0].evidence).toEqual([
      "Jiang 2024 PLOS ONE (PMC11253968)",
      "Health Canada office IAQ guidance",
      "Penn State humidity extension",
    ]);
  });

  it("the committed src/insight-seed.js is exactly what the seed list generates", () => {
    const regenerated = renderSeedModule(parseSeedInsights(readFileSync(join(root, SEED_MD_PATH), "utf-8")));
    expect(readFileSync(join(root, SEED_MODULE_PATH), "utf-8")).toBe(regenerated);
    expect(SEED_INSIGHT_QUEUE.insights).toHaveLength(12);
  });

  it("the seed copy matches the content engine's seed list when that checkout is present", () => {
    const source = join(homedir(), "dev", "benjis-content-engine", "docs", "research", "seed-insights.md");
    if (!existsSync(source)) return;
    expect(readFileSync(join(root, SEED_MD_PATH), "utf-8")).toBe(readFileSync(source, "utf-8"));
  });
});

describe("queue seeding", () => {
  it("writes the seed once when the queue has never been stored, and shows 12 pending items", async () => {
    const env = makeEnv({ STATUS: createMockKV({}) });
    const html = await (await worker.fetch(getRequest("/insights/queue"), env, {})).text();
    expect(env.STATUS._calls().put).toBe(1);
    expect(html).toContain("Rank 1");
    expect(html).toContain("Rank 12");
    const stored = JSON.parse(await env.STATUS.get(ITEMS_KEY));
    expect(stored.insights).toHaveLength(12);
    expect(stored.insights[0].id).toBe("seed-01-winter-heating-dry-air-and-office-plants");
  });

  it("does not reseed a stored list, so decisions made on the page survive a reload", async () => {
    const env = makeEnv({
      STATUS: createMockKV({
        [ITEMS_KEY]: JSON.stringify({ ...SEED_INSIGHT_QUEUE, insights: SEED_INSIGHT_QUEUE.insights.slice(0, 3) }),
        [STATE_KEY]: JSON.stringify({
          "seed-01-winter-heating-dry-air-and-office-plants": {
            status: "skipped", order: null, decided_at: "2026-11-28T10:00:00Z", decided_by: "jp@benjis.com",
          },
        }),
      }),
    });
    const html = await (await worker.fetch(getRequest("/insights/queue"), env, {})).text();
    expect(env.STATUS._calls().put).toBe(0);
    expect(html).not.toContain("Rank 12");
    const stored = JSON.parse(await env.STATUS.get(ITEMS_KEY));
    expect(stored.insights).toHaveLength(3);
  });
});
