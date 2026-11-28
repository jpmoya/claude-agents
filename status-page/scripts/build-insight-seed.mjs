// scripts/build-insight-seed.mjs — regenerates src/insight-seed.js from seed/seed-insights.md.
// Run `node scripts/build-insight-seed.mjs` after changing the seed copy; test/insight-seed.test.js
// fails until the committed module matches the parser's output.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseSeedInsights } from "../src/insight-seed-parse.js";
import { renderSeedModule, SEED_MD_PATH, SEED_MODULE_PATH } from "../src/insight-seed-module.js";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const markdown = readFileSync(join(root, SEED_MD_PATH), "utf-8");
writeFileSync(join(root, SEED_MODULE_PATH), renderSeedModule(parseSeedInsights(markdown)));
console.log(`wrote ${SEED_MODULE_PATH}`);
