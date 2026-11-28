// src/insight-seed-module.js — the text of the generated src/insight-seed.js. Shared by
// scripts/build-insight-seed.mjs (writes it) and test/insight-seed.test.js (compares it).
export const SEED_MD_PATH = "seed/seed-insights.md";
export const SEED_MODULE_PATH = "src/insight-seed.js";

/**
 * @param {unknown} snapshot the parseSeedInsights() result
 * @returns {string} the module source, ending in a newline
 */
export function renderSeedModule(snapshot) {
  return `// GENERATED from ${SEED_MD_PATH} by scripts/build-insight-seed.mjs. Do not edit by hand.
// The Worker seeds the insight queue from this when the queue is empty (see readQueueRecords).

export const SEED_INSIGHT_QUEUE = ${JSON.stringify(snapshot, null, 2)};
`;
}
