// src/insight-seed-parse.js — turns the seed insights list (seed/seed-insights.md, a copy of
// benjis-content-engine docs/research/seed-insights.md) into the insight queue snapshot. Pure, no
// I/O: scripts/build-insight-seed.mjs runs it to write src/insight-seed.js, and the test suite runs
// it again to prove the committed output still matches the seed. The output must stay identical to
// what skills/orchestrate/push-insight-queue.sh pushes (same ids, question, takeaway, evidence,
// angle), so a later manual push replaces nothing that the seed already holds.
//
// An insight is only queued when the seed gives it both a question and an answer (the seed's
// "Question" and "Answer" lines). Ranked topics without those are left out until they are written.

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
 * The takeaway: the first two sentences of the seed's Answer, copied as written.
 * @param {string} answer
 * @returns {string}
 */
export function takeawayFromAnswer(answer) {
  // "et al." is an abbreviation, not the end of a sentence; protect it while splitting.
  const SAFE = "\u0001";
  return answer
    .trim()
    .replace(/et al\./g, `et al${SAFE}`)
    .split(/(?<=[.!?])\s+(?=[A-Z("])/)
    .slice(0, 2)
    .join(" ")
    .split(SAFE)
    .join(".")
    .trim();
}

/**
 * @param {string} markdown the seed file's text
 * @returns {{generated_at: string, insights: {id: string, rank: number, title: string, question: string, takeaway: string, evidence: string[], angle: string}[]}}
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

  const examples = new Map();
  const exampleRe = /\*\*(\d+)\. [^*]+\*\*\s*\n- Question: "([^"]+)"\s*\n- Answer: ([^\n]+)/g;
  for (const m of markdown.matchAll(exampleRe)) {
    examples.set(Number(m[1]), { question: m[2].trim(), takeaway: takeawayFromAnswer(m[3]) });
  }

  const insights = [];
  for (const row of rows.slice(0, MAX_INSIGHTS)) {
    const example = examples.get(row.rank);
    if (!example || !example.question || !example.takeaway) continue;
    insights.push({
      id: `seed-${String(row.rank).padStart(2, "0")}-${slug(row.topic)}`,
      rank: row.rank,
      title: row.topic,
      question: example.question,
      takeaway: example.takeaway,
      evidence: row.evidence
        .split(";")
        .map((part) => part.trim())
        .filter((part) => part !== "")
        .slice(0, 10),
      angle: row.angle,
    });
  }

  return { generated_at: SEED_GENERATED_AT, insights };
}
