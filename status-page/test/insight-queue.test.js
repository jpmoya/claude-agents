// Pure-function tests for src/insight-queue.js: the seed snapshot contract, the decide-body check,
// the state loader's tolerance of corrupt entries, and the grouping the page renders from.

import { describe, it, expect } from "vitest";
import {
  normalizeQueuePush,
  loadQueueItems,
  loadQueueState,
  isValidDecision,
  applyDecision,
  markWritten,
  nextApproved,
  buildQueueView,
} from "../src/insight-queue.js";

const NOW = "2026-11-28T18:00:00.000Z";

function insight(id, rank, extra = {}) {
  return {
    id,
    rank,
    title: `Title ${id}`,
    question: `Question for ${id}?`,
    takeaway: `Takeaway for ${id}.`,
    evidence: [],
    angle: "",
    ...extra,
  };
}

const ITEMS = {
  generated_at: "2026-11-28T17:00:00Z",
  insights: [insight("a", 1), insight("b", 2), insight("c", 3)],
};

describe("normalizeQueuePush", () => {
  it("accepts a valid snapshot and drops unknown fields", () => {
    const out = normalizeQueuePush({
      generated_at: "2026-11-28T17:00:00Z",
      extra: true,
      insights: [{ ...insight("seed-01-x", 1, { question: "Why?", takeaway: "Because." }), junk: 1 }],
    });
    expect(out.insights[0]).toEqual({
      id: "seed-01-x",
      rank: 1,
      title: "Title seed-01-x",
      question: "Why?",
      takeaway: "Because.",
      evidence: [],
      angle: "",
    });
    expect(out.extra).toBeUndefined();
  });

  it("rejects an insight with a blank or missing question or takeaway", () => {
    const ok = { generated_at: "2026-11-28T17:00:00Z" };
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { question: "   " })] })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { question: null })] })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { takeaway: "" })] })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { takeaway: undefined })] })).toBeNull();
  });

  it("keeps the takeaway with the question", () => {
    const out = normalizeQueuePush({
      generated_at: "2026-11-28T17:00:00Z",
      insights: [insight("a", 1, { question: "Why?", takeaway: "Because. Yes." })],
    });
    expect(out.insights[0].takeaway).toBe("Because. Yes.");
  });

  it("rejects non-object bodies, bad timestamps, bad ids, duplicate ids and too many items", () => {
    const ok = { generated_at: "2026-11-28T17:00:00Z", insights: [] };
    expect(normalizeQueuePush(null)).toBeNull();
    expect(normalizeQueuePush([])).toBeNull();
    expect(normalizeQueuePush({ ...ok, generated_at: "nope" })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("-bad", 1)] })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1), insight("a", 2)] })).toBeNull();
    const many = Array.from({ length: 51 }, (_, i) => insight(`i-${i}`, i + 1));
    expect(normalizeQueuePush({ ...ok, insights: many })).toBeNull();
  });

  it("rejects evidence that is not an array of short strings", () => {
    const ok = { generated_at: "2026-11-28T17:00:00Z" };
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { evidence: "x" })] })).toBeNull();
    expect(normalizeQueuePush({ ...ok, insights: [insight("a", 1, { evidence: [5] })] })).toBeNull();
    expect(
      normalizeQueuePush({ ...ok, insights: [insight("a", 1, { evidence: Array(11).fill("x") })] }),
    ).toBeNull();
  });
});

describe("loadQueueItems / loadQueueState", () => {
  it("returns null for missing or unreadable item records", () => {
    expect(loadQueueItems(null)).toBeNull();
    expect(loadQueueItems("{oops")).toBeNull();
    expect(loadQueueItems(JSON.stringify({ generated_at: "x" }))).toBeNull();
  });

  it("reads back the stored received_at", () => {
    const raw = JSON.stringify({ ...ITEMS, received_at: NOW });
    expect(loadQueueItems(raw).received_at).toBe(NOW);
  });

  it("drops corrupt state entries instead of failing the whole record", () => {
    const raw = JSON.stringify({
      a: { status: "approved", order: 1, decided_at: NOW, decided_by: "x" },
      b: { status: "published", order: null },
      c: { status: "approved", order: "first" },
      "Bad Id": { status: "approved", order: 2 },
    });
    expect(Object.keys(loadQueueState(raw))).toEqual(["a"]);
    expect(loadQueueState("{oops")).toEqual({});
    expect(loadQueueState(null)).toEqual({});
  });
});

describe("isValidDecision", () => {
  it("accepts each action with the direction it needs", () => {
    expect(isValidDecision({ id: "a", action: "approve" })).toBe(true);
    expect(isValidDecision({ id: "a", action: "skip" })).toBe(true);
    expect(isValidDecision({ id: "a", action: "restore" })).toBe(true);
    expect(isValidDecision({ id: "a", action: "reorder", direction: "up" })).toBe(true);
    expect(isValidDecision({ id: "a", action: "reorder", direction: "down" })).toBe(true);
  });

  it("rejects a bad id, an unknown action, a reorder without a direction, and a stray direction", () => {
    expect(isValidDecision({ id: undefined, action: "approve" })).toBe(false);
    expect(isValidDecision({ id: "A", action: "approve" })).toBe(false);
    expect(isValidDecision({ id: "a", action: "delete" })).toBe(false);
    expect(isValidDecision({ id: "a", action: "reorder" })).toBe(false);
    expect(isValidDecision({ id: "a", action: "reorder", direction: "left" })).toBe(false);
    expect(isValidDecision({ id: "a", action: "skip", direction: "up" })).toBe(false);
  });
});

describe("applyDecision", () => {
  it("404s on an id the snapshot does not contain", () => {
    expect(applyDecision(ITEMS, {}, { id: "zz", action: "approve" }, "x", NOW)).toEqual({ error: 404 });
  });

  it("approve numbers from max + 1 and does not renumber earlier items", () => {
    let r = applyDecision(ITEMS, {}, { id: "c", action: "approve" }, "x", NOW);
    r = applyDecision(ITEMS, r.state, { id: "a", action: "approve" }, "x", NOW);
    expect(r.state.c.order).toBe(1);
    expect(r.state.a.order).toBe(2);
  });

  it("reorder swaps orders, leaving other items alone", () => {
    let state = {};
    for (const id of ["a", "b", "c"]) {
      state = applyDecision(ITEMS, state, { id, action: "approve" }, "x", NOW).state;
    }
    const r = applyDecision(ITEMS, state, { id: "b", action: "reorder", direction: "down" }, "x", NOW);
    expect(r.state.b.order).toBe(3);
    expect(r.state.c.order).toBe(2);
    expect(r.state.a.order).toBe(1);
  });

  it("a skipped item is not in the approved order and restore puts it back to pending", () => {
    let state = applyDecision(ITEMS, {}, { id: "a", action: "approve" }, "x", NOW).state;
    state = applyDecision(ITEMS, state, { id: "a", action: "skip" }, "x", NOW).state;
    expect(state.a.order).toBeNull();
    expect(nextApproved(ITEMS, state)).toBeNull();
    state = applyDecision(ITEMS, state, { id: "a", action: "restore" }, "x", NOW).state;
    expect(state.a.status).toBe("pending");
  });
});

describe("markWritten and nextApproved", () => {
  it("walks the queue in order, one written item at a time", () => {
    let state = {};
    for (const id of ["b", "a"]) {
      state = applyDecision(ITEMS, state, { id, action: "approve" }, "x", NOW).state;
    }
    expect(nextApproved(ITEMS, state).id).toBe("b");
    state = markWritten(ITEMS, state, "b", NOW).state;
    expect(nextApproved(ITEMS, state).id).toBe("a");
    state = markWritten(ITEMS, state, "a", NOW).state;
    expect(nextApproved(ITEMS, state)).toBeNull();
  });

  it("404s for an id that is neither in the snapshot nor in state", () => {
    expect(markWritten(ITEMS, {}, "zz", NOW)).toEqual({ error: 404 });
  });

  it("skips approved ids whose item has dropped out of the snapshot", () => {
    let state = applyDecision(ITEMS, {}, { id: "a", action: "approve" }, "x", NOW).state;
    state = applyDecision(ITEMS, state, { id: "b", action: "approve" }, "x", NOW).state;
    const shrunk = { ...ITEMS, insights: [insight("b", 2)] };
    expect(nextApproved(shrunk, state).id).toBe("b");
  });
});

describe("buildQueueView", () => {
  it("groups pending by rank, approved by order, skipped by rank, and leaves written out", () => {
    let state = {};
    state = applyDecision(ITEMS, state, { id: "c", action: "approve" }, "x", NOW).state;
    state = applyDecision(ITEMS, state, { id: "b", action: "skip" }, "x", NOW).state;
    const view = buildQueueView(ITEMS, state);
    expect(view.pending.map((i) => i.id)).toEqual(["a"]);
    expect(view.approved.map((i) => i.id)).toEqual(["c"]);
    expect(view.skipped.map((i) => i.id)).toEqual(["b"]);
    state = markWritten(ITEMS, state, "c", NOW).state;
    const after = buildQueueView(ITEMS, state);
    expect(after.approved).toEqual([]);
    expect(after.pending.map((i) => i.id)).toEqual(["a"]);
  });
});
