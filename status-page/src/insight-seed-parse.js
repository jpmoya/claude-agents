// src/insight-seed-parse.js — turns the seed insights list (seed/seed-insights.md, a copy of
// benjis-content-engine docs/research/seed-insights.md) into the insight queue snapshot. Pure, no
// I/O: scripts/build-insight-seed.mjs runs it to write src/insight-seed.js, and the test suite runs
// it again to prove the committed output still matches the seed. The output must stay identical to
// what skills/orchestrate/push-insight-queue.sh pushes (same ids, question, evidence, angle), so a
// later manual push replaces nothing that the seed already holds.

// The research pass date, so the generated snapshot is deterministic.
export const SEED_GENERATED_AT = "2026-11-23T00:00:00Z";

const MAX_INSIGHTS = 50;

function slug(value) {
  return value
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 50)
    .replace(/^-+|-+$/g, "");
}

/**
 * @param {string} markdown the seed file's text
 * @returns {{generated_at: string, insights: {id: string, rank: number, title: string, question: string | null, evidence: string[], angle: string}[]}}
 */
export function parseSeedInsights(markdown) {
  const rows = [];
  for (const line of markdown.split(/\r?\n/)) {
    const m = /^\|\s*(\d+)\s*\|(.+)\|\s*$/.exec(line);
    if (!m) continue;
    const cells = m[2].split("|").map((c) => c.trim());
    if (cells.length < 4) continue;
    rows.push({ rank: Number(m[1]), topic: cells[0], evidence: cells[2], angle: cells[3] });
  }

  const questions = new Map();
  const questionRe = /\*\*(\d+)\. [^*]+\*\*\s*\n- Question: "([^"]+)"/g;
  for (const m of markdown.matchAll(questionRe)) {
    questions.set(Number(m[1]), m[2].trim());
  }

  const insights = rows.slice(0, MAX_INSIGHTS).map((row) => ({
    id: `seed-${String(row.rank).padStart(2, "0")}-${slug(row.topic)}`,
    rank: row.rank,
    title: row.topic,
    question: questions.get(row.rank) ?? null,
    evidence: row.evidence
      .split(";")
      .map((part) => part.trim())
      .filter((part) => part !== "")
      .slice(0, 10),
    angle: row.angle,
  }));

  return { generated_at: SEED_GENERATED_AT, insights };
}
