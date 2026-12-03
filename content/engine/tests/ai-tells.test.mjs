// #892: the A1-A9 AI-tells rules in skills/blog-seo-aeo/ai-tells.mjs (pure module, no site, no gray-matter).
// Run: node --test content/engine/tests/ai-tells.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { analyse, prepare, formatDetail } from "../../../skills/blog-seo-aeo/ai-tells.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const MODULE = path.resolve(HERE, "../../../skills/blog-seo-aeo/ai-tells.mjs");

// body-only post: no frontmatter fields, so the scanned text is exactly the body
const run = (body, opts) => analyse(prepare({}, body), opts);
const get = (r, id) => r.checks.find((c) => c.id === id);
const hits = (body, id, opts) => get(run(body, opts), id).count;
const status = (body, id, opts) => get(run(body, opts), id).status;
// n plain words that trigger no rule ("fern fern fern."), in 10-word sentences
const filler = (n) =>
  Array.from({ length: n }, (_, i) => ((i + 1) % 10 === 0 || i === n - 1 ? "fern." : "fern")).join(" ");

test("module: nine checks A1..A9 in order, exact labels, every status PASS on clean text", () => {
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
    ],
  );
  assert.deepEqual(r.checks.map((c) => c.id), ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9"]);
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
test("A3: 1 hit is WARN, 2 hits FAIL", () => {
  assert.equal(status("This is not just a plant.", "A3"), "WARN");
  assert.equal(status("This is not just a plant. It's not the light, it's the water.", "A3"), "FAIL");
});

// --- A4 -------------------------------------------------------------------------------------------
test("A4: trailing ', highlighting' clause warns", () => {
  assert.equal(hits("Plants were added, highlighting the lobby.", "A4"), 1);
  assert.equal(status("Plants were added, highlighting the lobby.", "A4"), "WARN");
});
test("A4 look-alike: sentence-opening 'Highlighting'", () => {
  assert.equal(hits("Highlighting the lobby was the goal.", "A4"), 0);
});

// --- A5 -------------------------------------------------------------------------------------------
test("A5: one 'Moreover,' opener in 400 words is WARN (2.5 per 1000)", () => {
  const r = run(`${filler(397)} Moreover, ferns grow.`);
  assert.equal(r.words, 400);
  assert.equal(get(r, "A5").count, 1);
  assert.equal(get(r, "A5").status, "WARN");
});
test("A5: 3 openers in exactly 1000 words is WARN (3.0 is not > 3)", () => {
  const r = run(`${filler(991)} Moreover, ferns grow. Additionally, ferns grow. Indeed, ferns grow.`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A5").count, 3);
  assert.equal(get(r, "A5").status, "WARN");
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
test("A6: 9 triads in 100 words is WARN", () => {
  const r = run(`${"Ferns, palms and ivy. ".repeat(9)}${filler(64)}`);
  assert.equal(r.words, 100);
  assert.equal(get(r, "A6").count, 9);
  assert.equal(get(r, "A6").status, "WARN");
});
test("A6: exactly 8 triads per 1000 words is PASS (8.0 is not > 8), 9 is WARN", () => {
  const eight = run(`${"Ferns, palms and ivy. ".repeat(8)}${filler(968)}`);
  assert.equal(eight.words, 1000);
  assert.equal(get(eight, "A6").count, 8);
  assert.equal(get(eight, "A6").status, "PASS");
  const nine = run(`${"Ferns, palms and ivy. ".repeat(9)}${filler(964)}`);
  assert.equal(nine.words, 1000);
  assert.equal(get(nine, "A6").status, "WARN");
});
test("A6 look-alike: one triad in 1000 words is PASS", () => {
  const r = run(`Ferns, palms and ivy. ${filler(996)}`);
  assert.equal(r.words, 1000);
  assert.equal(get(r, "A6").count, 1);
  assert.equal(get(r, "A6").status, "PASS");
});

// --- A7 -------------------------------------------------------------------------------------------
test("A7: an emoji warns", () => {
  assert.equal(hits("Water weekly 🌿", "A7"), 1);
  assert.equal(status("Water weekly 🌿", "A7"), "WARN");
});
test("A7 look-alike: a text smiley", () => {
  assert.equal(hits("Water weekly :)", "A7"), 0);
});

// --- A8 -------------------------------------------------------------------------------------------
test("A8: a Title Case heading warns", () => {
  assert.equal(hits("## How To Water Office Plants\n\nText.", "A8"), 1);
  assert.equal(status("## How To Water Office Plants\n\nText.", "A8"), "WARN");
});
test("A8 look-alike: a sentence-case heading with a proper noun", () => {
  assert.equal(hits("## How often should Benji's water a Ficus?\n\nText.", "A8"), 0);
});
test("A8: a '#' line inside a fenced code block is not a heading", () => {
  assert.equal(hits("```\n# Water Office Plants Daily\n```\n", "A8"), 0);
});

// --- A9 -------------------------------------------------------------------------------------------
test("A9: 4 '**Label:** text' bullets warn", () => {
  const body = "- **Light:** bright\n".repeat(4);
  assert.equal(hits(body, "A9"), 4);
  assert.equal(status(body, "A9"), "WARN");
});
test("A9 look-alike: 3 such bullets PASS", () => {
  const body = "- **Light:** bright\n".repeat(3);
  assert.equal(hits(body, "A9"), 3);
  assert.equal(status(body, "A9"), "PASS");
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
