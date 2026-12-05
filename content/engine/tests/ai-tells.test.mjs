// #892: the A1-A10 AI-tells rules in skills/blog-seo-aeo/ai-tells.mjs (pure module, no site, no gray-matter).
// #895: every rule is strict (PASS or FAIL, no WARN tier); the writer skill skills/ai-tells/ reuses the module.
// #904: A10, at most one em or en dash in the scanned text.
// Run: node --test content/engine/tests/ai-tells.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  analyse as analyseModule,
  prepare,
  formatDetail,
  aiTellsOptions,
  A1_WORDS,
  A2_PHRASES,
} from "../../../skills/blog-seo-aeo/ai-tells.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const MODULE = path.resolve(HERE, "../../../skills/blog-seo-aeo/ai-tells.mjs");
const RUNNER = path.resolve(HERE, "../../../skills/ai-tells/check.mjs");
const WRITER_SKILL = path.resolve(HERE, "../../../skills/ai-tells/SKILL.md");
const CHECK = path.resolve(HERE, "../../../skills/blog-seo-aeo/check.mjs");

// #895 AC 4: every analyse() call in this file goes through here, so the last test can assert no status is WARN
const SEEN_STATUSES = new Set();
const analyse = (...args) => {
  const r = analyseModule(...args);
  for (const c of r.checks) SEEN_STATUSES.add(c.status);
  return r;
};

// body-only post: no frontmatter fields, so the scanned text is exactly the body
const run = (body, opts) => analyse(prepare({}, body), opts);
const get = (r, id) => r.checks.find((c) => c.id === id);
const hits = (body, id, opts) => get(run(body, opts), id).count;
const status = (body, id, opts) => get(run(body, opts), id).status;
// n plain words that trigger no rule ("fern fern fern."), in 10-word sentences
const filler = (n) =>
  Array.from({ length: n }, (_, i) => ((i + 1) % 10 === 0 || i === n - 1 ? "fern." : "fern")).join(" ");

test("module: ten checks A1..A10 in order, exact labels, every status PASS on clean text", () => {
  const r = run(filler(50));
  assert.equal(r.words, 50);
  assert.deepEqual(
    r.checks.map((c) => c.label),
    [
      "A1 no AI-favoured words",
      "A2 no stock AI phrases",
      'A3 negative parallelism ("not X, it\'s Y")',
      'A4 trailing "-ing" commentary clauses',
      "A5 transition openers (Additionally, Moreover...)",
      "A6 lists-of-three density",
      "A7 no emoji",
      "A8 no Title Case headings",
      'A9 "**Label:** text" bullet runs',
      "A10 at most one em/en dash",
    ],
  );
  assert.deepEqual(r.checks.map((c) => c.id), ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A10"]);
  for (const c of r.checks) {
    assert.equal(c.status, "PASS", c.id);
    assert.equal(c.count, 0, c.id);
    assert.deepEqual(c.snippets, [], c.id);
  }
});

test("module: imports only node: built-ins (or nothing)", () => {
  const src = fs.readFileSync(MODULE, "utf8");
  for (const m of src.matchAll(/^\s*import\s[^;]*?from\s+["']([^"']+)["']/gm)) {
    assert.match(m[1], /^node:/, `non-builtin import ${m[1]}`);
  }
  assert.doesNotMatch(src, /\bimport\s*\(/, "no dynamic imports");
});

// --- A1 -------------------------------------------------------------------------------------------
test("A1: 'delve' is an AI-favoured word and fails on one hit", () => {
  assert.equal(hits("We delve into watering.", "A1"), 1);
  assert.equal(status("We delve into watering.", "A1"), "FAIL");
});
test("A1 look-alike: 'delivery' is not a substring match", () => {
  assert.equal(hits("The delivery van left at noon.", "A1"), 0);
});
test("A1 look-alike: an A1 word inside a longer word, on either side, does not fire", () => {
  assert.equal(hits("A nonvital task.", "A1"), 0, "leading boundary: 'vital' after 'non'");
  assert.equal(hits("Its robustness held.", "A1"), 0, "trailing boundary: 'robust' before 'ness'");
  assert.equal(hits("A vital task. It is robust.", "A1"), 2, "the bare words still fire");
});
test("A1: a hyphen in an entry matches a hyphen or a space", () => {
  assert.equal(hits("A cutting-edge tool and a cutting edge tool.", "A1"), 2);
});
test("A1 allow_words removes a word (case-insensitive)", () => {
  assert.equal(hits("Our journey began here.", "A1", { allowWords: ["journey"] }), 0);
  assert.equal(hits("Our journey began here.", "A1", { allowWords: ["JOURNEY"] }), 0);
  assert.equal(hits("Our journey began here.", "A1"), 1);
});
test("A1 extra_banned_words adds a word, whole word, case-insensitive", () => {
  assert.equal(hits("A synergistic team.", "A1", { extraBannedWords: ["synergistic"] }), 1);
  assert.equal(hits("A Synergistic team.", "A1", { extraBannedWords: ["synergistic"] }), 1);
  assert.equal(hits("A synergistically run team.", "A1", { extraBannedWords: ["synergistic"] }), 0);
});
test("A1 look-alike: 'synergistic' with no override", () => {
  assert.equal(hits("A synergistic team.", "A1"), 0);
});
test("A1 extra entries are regex-escaped and their hyphens match a space", () => {
  assert.equal(hits("We use c++ daily.", "A1", { extraBannedWords: ["c++"] }), 1);
  assert.equal(hits("A next gen tool.", "A1", { extraBannedWords: ["next-gen"] }), 1);
});

// --- A2 -------------------------------------------------------------------------------------------
test("A2: stock phrase with a curly apostrophe is normalised and fails", () => {
  assert.equal(hits("It’s worth noting that light matters.", "A2"), 1);
  assert.equal(status("It’s worth noting that light matters.", "A2"), "FAIL");
});
test("A2 look-alike: 'worth a note' is not the phrase", () => {
  assert.equal(hits("It was worth a note in the log.", "A2"), 0);
});
test("A2 look-alike: 'play a key role' is not 'plays a key role'", () => {
  assert.equal(hits("Plants play a key role.", "A2"), 0);
});
test("A2: 'Navigate the options' fires", () => {
  assert.equal(hits("Navigate the options below.", "A2"), 1);
});
test("A2 look-alike: 'navigate to the site' does not fire", () => {
  assert.equal(hits("Technicians navigate to the site each morning.", "A2"), 0);
});
test("A2: phrases are bounded by non-letters", () => {
  assert.equal(hits("Keep it within summary tables.", "A2"), 0, "leading boundary: 'in summary' inside 'within summary'");
  assert.equal(hits("The world offers many ferns.", "A2"), 0, "trailing boundary: 'the world of' inside 'the world offers'");
  assert.equal(hits("We wrote it in summary form.", "A2"), 1);
  assert.equal(hits("Ferns from the world of botany.", "A2"), 1);
});
test("A2: 'landscape of' is not a stock phrase (dropped for the interiorscaping brand)", () => {
  assert.equal(hits("The landscape of the lobby changed.", "A2"), 0);
});
test("A2: allow_words removes a stock phrase", () => {
  assert.equal(hits("When it comes to ferns, water less.", "A2", { allowWords: ["When it comes to"] }), 0);
});
test("A1 and A2 both count 'plays a crucial role'", () => {
  const r = run("Light plays a crucial role.");
  assert.equal(get(r, "A1").count, 1);
  assert.equal(get(r, "A2").count, 1);
});

// --- A3 -------------------------------------------------------------------------------------------
test("A3 (1): 'is not just' fires", () => {
  assert.equal(hits("This is not just a plant.", "A3"), 1);
});
test("A3 (2): 'Not only ..., but' fires", () => {
  assert.equal(hits("Not only do plants clean air, but they also calm people.", "A3"), 1);
});
test("A3 (2) look-alike: bare 'not only' with no 'but'", () => {
  assert.equal(hits("The service is not only for big projects.", "A3"), 0);
});
test("A3 (3): 'It's not X, it's Y' fires", () => {
  assert.equal(hits("It's not the light, it's the water.", "A3"), 1);
});
test("A3 (3) look-alike: 'It's not hard to water a fern'", () => {
  assert.equal(hits("It's not hard to water a fern.", "A3"), 0);
});
test("A3 (4): sentence-opening 'At the end of the day,' fires", () => {
  assert.equal(hits("Prices vary. At the end of the day, care matters.", "A3"), 1);
});
test("A3 (4) look-alike: 'at the end of the day' mid-sentence", () => {
  assert.equal(hits("Hours are submitted at the end of the day.", "A3"), 0);
  assert.equal(hits("Hours submitted at the end of the day, then approved.", "A3"), 0);
});
test("A3 (4) look-alike: capitalised but mid-sentence (anchor) and lowercase at a sentence start (case)", () => {
  assert.equal(hits("We log hours At the end of the day, then rest.", "A3"), 0);
  assert.equal(hits("Prices vary. at the end of the day, care matters.", "A3"), 0);
});
test("A3 (5): 'whether you're X or Y' fires", () => {
  assert.equal(hits("Whether you're a manager or a tech, read on.", "A3"), 1);
});
test("A3 (5) look-alike: 'whether you're' with no 'or'", () => {
  assert.equal(hits("This works whether you're already on Copper CRM.", "A3"), 0);
});
test("A3 (6): 'not because X, but' fires", () => {
  assert.equal(hits("Plants droop not because of light, but because of water.", "A3"), 1);
});
test("A3: 1 hit FAILs, 2 hits FAIL", () => {
  assert.equal(status("This is not just a plant.", "A3"), "FAIL");
  assert.equal(status("This is not just a plant. It's not the light, it's the water.", "A3"), "FAIL");
});

// --- A4 -------------------------------------------------------------------------------------------
test("A4: trailing ', highlighting' clause fails", () => {
  assert.equal(hits("Plants were added, highlighting the lobby.", "A4"), 1);
  assert.equal(status("Plants were added, highlighting the lobby.", "A4"), "FAIL");
});
test("A4 look-alike: sentence-opening 'Highlighting'", () => {
  assert.equal(hits("Highlighting the lobby was the goal.", "A4"), 0);
});

// --- A5 -------------------------------------------------------------------------------------------
test("A5: one 'Moreover,' opener in 400 words FAILs (2.5 per 1000)", () => {
  const r = run(`${filler(397)} Moreover, ferns grow.`);
  assert.equal(r.words, 400);
  assert.equal(get(r, "A5").count, 1);
  assert.equal(get(r, "A5").status, "FAIL");
});
test("A5: 3 openers in exactly 1000 words FAILs (no density allowance)", () => {
  const r = run(`${filler(991)} Moreover, ferns grow. Additionally, ferns grow. Indeed, ferns grow.`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A5").count, 3);
  assert.equal(get(r, "A5").status, "FAIL");
});
test("A5: 4 openers in 1000 words is FAIL", () => {
  const r = run(`${filler(988)} Moreover, ferns grow. Additionally, ferns grow. Indeed, ferns grow. Overall, ferns grow.`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A5").count, 4);
  assert.equal(get(r, "A5").status, "FAIL");
});
test("A5 look-alike: 'moreover,' that does not open a sentence", () => {
  assert.equal(hits("He did it moreover, without asking.", "A5"), 0);
});
test("A5 look-alike: capitalised but mid-sentence (anchor) and lowercase at a sentence start (case)", () => {
  assert.equal(hits("He did it Moreover, without asking.", "A5"), 0);
  assert.equal(hits("Prices vary. moreover, care matters.", "A5"), 0);
});
test("A5: an opener at the start of a paragraph counts", () => {
  assert.equal(hits("## Why water?\n\nMoreover, ferns grow.", "A5"), 1);
});

// --- A6 -------------------------------------------------------------------------------------------
test("A6: 9 triads in 100 words FAILs", () => {
  const r = run(`${"Ferns, palms and ivy. ".repeat(9)}${filler(64)}`);
  assert.equal(r.words, 100);
  assert.equal(get(r, "A6").count, 9);
  assert.equal(get(r, "A6").status, "FAIL");
});
test("A6: exactly 8 triads per 1000 words is PASS (8.0 is not > 8), 9 FAILs", () => {
  const eight = run(`${"Ferns, palms and ivy. ".repeat(8)}${filler(968)}`);
  assert.equal(eight.words, 1000);
  assert.equal(get(eight, "A6").count, 8);
  assert.equal(get(eight, "A6").status, "PASS");
  const nine = run(`${"Ferns, palms and ivy. ".repeat(9)}${filler(964)}`);
  assert.equal(nine.words, 1000);
  assert.equal(get(nine, "A6").status, "FAIL");
});
test("A6 look-alike: one triad in 1000 words is PASS", () => {
  const r = run(`Ferns, palms and ivy. ${filler(996)}`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A6").count, 1);
  assert.equal(get(r, "A6").status, "PASS");
});

// --- A7 -------------------------------------------------------------------------------------------
test("A7: an emoji fails", () => {
  assert.equal(hits("Water weekly 🌿", "A7"), 1);
  assert.equal(status("Water weekly 🌿", "A7"), "FAIL");
});
test("A7 look-alike: a text smiley", () => {
  assert.equal(hits("Water weekly :)", "A7"), 0);
});

// --- A8 -------------------------------------------------------------------------------------------
test("A8: a Title Case heading fails", () => {
  assert.equal(hits("## How To Water Office Plants\n\nText.", "A8"), 1);
  assert.equal(status("## How To Water Office Plants\n\nText.", "A8"), "FAIL");
});
test("A8 look-alike: a sentence-case heading with a proper noun", () => {
  assert.equal(hits("## How often should Benji's water a Ficus?\n\nText.", "A8"), 0);
});
test("A8: a '#' line inside a fenced code block is not a heading", () => {
  assert.equal(hits("```\n# Water Office Plants Daily\n```\n", "A8"), 0);
});

// --- A9 -------------------------------------------------------------------------------------------
test("A9: 4 '**Label:** text' bullets fail", () => {
  const body = "- **Light:** bright\n".repeat(4);
  assert.equal(hits(body, "A9"), 4);
  assert.equal(status(body, "A9"), "FAIL");
});
test("A9 look-alike: 3 such bullets PASS", () => {
  const body = "- **Light:** bright\n".repeat(3);
  assert.equal(hits(body, "A9"), 3);
  assert.equal(status(body, "A9"), "PASS");
});

// --- A10 (#904) -----------------------------------------------------------------------------------
test("A10: no dash is PASS", () => {
  assert.equal(hits("Water weekly.", "A10"), 0);
  assert.equal(status("Water weekly.", "A10"), "PASS");
});
test("A10: one em dash or one en dash is PASS", () => {
  for (const body of ["Water weekly — less in winter.", "Water 5–7 days apart."]) {
    assert.equal(hits(body, "A10"), 1, body);
    assert.equal(status(body, "A10"), "PASS", body);
  }
});
test("A10: two dashes FAIL, em and en counted together", () => {
  const r = run("Water weekly — less in winter. Wait 5–7 days.");
  assert.equal(get(r, "A10").count, 2);
  assert.equal(get(r, "A10").status, "FAIL");
  assert.equal(formatDetail(get(r, "A10")), '2: "— less in winter" | "–7 days"');
});
test("A10: two dashes in one sentence are both counted", () => {
  assert.equal(hits("The fern — the big one — is dry.", "A10"), 2);
  assert.equal(status("The fern — the big one — is dry.", "A10"), "FAIL");
});
test("A10 look-alike: hyphens, double hyphens and a minus sign are not dashes", () => {
  assert.equal(hits("A well-drained pot -- or two - at −5 degrees.\n\n---\n\nText.", "A10"), 0);
});
test("A10: frontmatter fields and the body count together", () => {
  const r = analyse(prepare({ title: "Ferns — a guide" }, "Water weekly — less in winter."));
  assert.equal(get(r, "A10").count, 2);
  assert.equal(get(r, "A10").status, "FAIL");
});
test("A10: dashes in fenced code, inline code, link URLs and unscanned frontmatter keys are not counted", () => {
  const body = ["```\na — b — c\n```", "Run `a — b — c` now.", "See [care](/a—b—c)."].join("\n\n");
  const r = analyse(prepare({ category: "Care — and — tips" }, body));
  assert.equal(get(r, "A10").count, 0);
  assert.equal(get(r, "A10").status, "PASS");
});
test("A10: ai_tells overrides do not change the dash count", () => {
  assert.equal(status("One — two — three.", "A10", { allowWords: ["—", "–"] }), "FAIL");
});

// --- scanned text and detail ------------------------------------------------------------------------
test("prepare: reads title, description, shortAnswer and every faq question/answer, not other keys", () => {
  const fm = {
    title: "T delve",
    featuredImage: "/images/blog/delve.jpg",
    category: "delve",
    faq: [{ question: "Q?", answer: "A." }, { question: "Q2?", answer: "We delve here." }],
  };
  const r = analyse(prepare(fm, "Body."));
  assert.equal(get(r, "A1").count, 2);
  for (const k of ["description", "shortAnswer"]) {
    assert.equal(get(analyse(prepare({ [k]: "A robust plan." }, "Body.")), "A1").count, 1, k);
  }
});
test("prepare: strips fenced code, inline code, tags and link URLs; keeps link text", () => {
  const body = [
    "```\nwe delve here\n```",
    "Use `delve` as a name.",
    '<Callout kind="delve">Water.</Callout>',
    "See [care](/delve-guide) and [the robust guide](/x).",
  ].join("\n\n");
  const p = prepare({}, body);
  assert.doesNotMatch(p.text, /\/x|\/delve-guide|```|Callout/);
  assert.match(p.text, /See care and the robust guide\./);
  assert.equal(get(analyse(p), "A1").count, 1, "only 'robust' in the link text");
});
test("detail: count, then up to 3 quoted snippets joined by ' | '", () => {
  const r = run("Move vents, not just a few inches away. It's not the light, it's the water.");
  const c = get(r, "A3");
  assert.equal(formatDetail(c), '2: "not just a few inches" | "It\'s not the light, it\'s the water"');
  assert.equal(formatDetail(get(r, "A1")), "0");
  const many = get(run("Robust. Robust. Robust. Robust."), "A1");
  assert.equal(many.count, 4);
  assert.equal(many.snippets.length, 3);
});

// --- #895: strict rules, former-WARN inputs FAIL (AC 1), negatives stay PASS (AC 3) --------------------------------
const statusOf = (input, id) => get(analyse(input), id).status;
test("#895 AC 1 A3: exactly one 'not just' construction FAILs", () => {
  assert.equal(status(`It is not just water. ${filler(50)}`, "A3"), "FAIL");
});
test("#895 AC 1 A4: one ', highlighting the need' clause FAILs", () => {
  assert.equal(status(`Plants were moved, highlighting the need for light. ${filler(50)}`, "A4"), "FAIL");
});
test("#895 AC 1 A5: one 'Additionally,' opener at about 1 per 1000 words FAILs", () => {
  const r = run(`Additionally, ferns grow. ${filler(990)}`);
  assert.equal(r.words, 993);
  assert.equal(get(r, "A5").count, 1);
  assert.equal(get(r, "A5").status, "FAIL");
});
test("#895 AC 1 A6: 9 lists of three in 1000 words (above 8 per 1000) FAILs", () => {
  const r = run(`${"Ferns, palms and ivy. ".repeat(9)}${filler(964)}`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A6").count, 9);
  assert.equal(get(r, "A6").status, "FAIL");
});
test("#895 AC 1 A7: one emoji FAILs", () => {
  assert.equal(status(`${filler(50)} 🌿`, "A7"), "FAIL");
});
test("#895 AC 1 A8: one Title Case heading passed in headings FAILs", () => {
  assert.equal(statusOf({ text: filler(50), headings: ["Why Office Plants Need Light"], rawBody: "" }, "A8"), "FAIL");
});
test("#895 AC 1 A9: four '- **Label:** text' bullets in rawBody FAIL", () => {
  const rawBody = "- **Light:** bright\n- **Water:** weekly\n- **Soil:** loose\n- **Pot:** drained\n";
  assert.equal(statusOf({ text: filler(50), headings: [], rawBody }, "A9"), "FAIL");
});
test("#895 AC 3: A6 at exactly 8 per 1000 words stays PASS", () => {
  const r = run(`${"Ferns, palms and ivy. ".repeat(8)}${filler(968)}`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A6").status, "PASS");
});
test("#895 AC 3: three '- **Label:** text' bullets stay PASS", () => {
  const rawBody = "- **Light:** bright\n- **Water:** weekly\n- **Soil:** loose\n";
  assert.equal(statusOf({ text: filler(50), headings: [], rawBody }, "A9"), "PASS");
});
test("#895 AC 3: a sentence-case heading stays PASS", () => {
  assert.equal(statusOf({ text: filler(50), headings: ["Why office plants need light"], rawBody: "" }, "A8"), "PASS");
});
test("#895 AC 3: clean filler stays PASS on every rule", () => {
  for (const c of run(filler(50)).checks) assert.equal(c.status, "PASS", c.id);
});

// --- #895 AC 8: aiTellsOptions lives in ai-tells.mjs (one rule source), check.mjs imports it ---------------------
test("#895 AC 8: aiTellsOptions is exported from ai-tells.mjs and validates ai_tells", () => {
  assert.deepEqual(aiTellsOptions({}), {});
  assert.deepEqual(aiTellsOptions({ ai_tells: { allow_words: ["journey"] } }), {
    extraBannedWords: [],
    allowWords: ["journey"],
  });
  assert.throws(() => aiTellsOptions({ ai_tells: [] }), /ai_tells: must be a mapping/);
  assert.throws(
    () => aiTellsOptions({ ai_tells: { allow_words: "x" } }),
    /ai_tells\.allow_words: must be a list of non-empty strings/,
  );
  assert.throws(() => aiTellsOptions({ ai_tells: { extra_banned_words: [" "] } }), /ai_tells\.extra_banned_words/);
});
test("#895 AC 8: check.mjs no longer defines aiTellsOptions", () => {
  assert.doesNotMatch(fs.readFileSync(CHECK, "utf8"), /function aiTellsOptions/);
});

// --- #895 AC 12/13: the writer skill skills/ai-tells/ ------------------------------------------------------------
test("#895 AC 12: skills/ai-tells/SKILL.md has a ### A1 .. ### A10 heading each, and its frontmatter name", () => {
  const md = fs.readFileSync(WRITER_SKILL, "utf8");
  assert.match(md, /^---\nname: ai-tells\ndescription: \S/);
  for (let i = 1; i <= 10; i++) assert.match(md, new RegExp(`^### A${i}\\b`, "m"), `### A${i}`);
});
test("#895 AC 13: the runner imports the one rule module and copies no A1 word or A2 phrase", () => {
  assert.ok(A1_WORDS.length > 50 && A2_PHRASES.length > 20);
  assert.ok(A1_WORDS.includes("robust") && A2_PHRASES.includes("when it comes to"));
  const src = fs.readFileSync(RUNNER, "utf8");
  assert.ok(src.includes("blog-seo-aeo/ai-tells.mjs"));
  for (const entry of [...A1_WORDS, ...A2_PHRASES]) {
    for (const q of ['"', "'", "`"]) {
      assert.ok(!src.toLowerCase().includes(`${q}${entry}${q}`), `runner holds the literal ${q}${entry}${q}`);
    }
  }
});

// --- #895 AC 4: keep last: no analyse() call in this file ever returned WARN ---------------------------------------
test("#895 AC 4: every status returned by analyse in this file is PASS or FAIL", () => {
  assert.ok(SEEN_STATUSES.size > 0);
  for (const s of SEEN_STATUSES) assert.ok(s === "PASS" || s === "FAIL", `status ${s}`);
  assert.doesNotMatch(fs.readFileSync(MODULE, "utf8"), /WARN/);
});
