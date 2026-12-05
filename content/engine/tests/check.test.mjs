// AC 2.5: check.mjs takes domain, blog path, CTA pattern, banned alt words and sitemap URL from the profile.
// Run: CHECK_NODE_MODULES=<node_modules with gray-matter> node --test content/engine/tests/check.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import http from "node:http";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, "../../..");
const CHECK = path.join(REPO, "skills/blog-seo-aeo/check.mjs");
const NM = process.env.CHECK_NODE_MODULES;
if (!NM) throw new Error("set CHECK_NODE_MODULES to a node_modules dir holding gray-matter");
const POST = fs.readFileSync(path.join(HERE, "fixtures/benjis/site/content/blog/winter-dry-air-office-plants.mdx"), "utf8");
const SLUG = "winter-dry-air-office-plants";

function site(body) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "check-site."));
  fs.mkdirSync(path.join(dir, "content/blog"), { recursive: true });
  fs.mkdirSync(path.join(dir, "public/images/blog"), { recursive: true });
  fs.writeFileSync(path.join(dir, `public/images/blog/${SLUG}.jpg`), "x");
  fs.writeFileSync(path.join(dir, `content/blog/${SLUG}.mdx`), body);
  fs.symlinkSync(NM, path.join(dir, "node_modules"));
  return dir;
}
const run = (args, env = {}) =>
  spawnSync("node", [CHECK, ...args], { encoding: "utf8", env: { ...process.env, ...env } });
const line = (out, id) => out.split("\n").find((l) => l.includes(` ${id} `)) || "";
const demoPost = POST.replace("[Talk to Benji's about plant maintenance →](/services/plant-maintenance)", "[Book a demo →](/demo)");

test("fixture post carries the benjis CTA", () => {
  assert.match(POST, /\[Talk to Benji's about plant maintenance →\]\(\/services\/plant-maintenance\)/);
});

test("no --brand is the benjis profile", () => {
  const dir = site(POST);
  const a = run([dir, SLUG]);
  const b = run([dir, SLUG, "--brand", "benjis"]);
  assert.equal(a.status, 0, a.stdout + a.stderr);
  assert.equal(a.stdout, b.stdout);
  assert.match(line(a.stdout, "C6"), /^PASS  C6 closing CTA 'Talk to Benji's about X →' links an internal path/);
});

test("field-services: a Talk to Benji's CTA fails C6", () => {
  const r = run([site(POST), SLUG, "--brand", "field-services"]);
  assert.equal(r.status, 1);
  assert.match(line(r.stdout, "C6"), /^FAIL  C6 closing CTA 'Book a demo →' links \/demo/);
});

test("field-services: Book a demo → /demo passes C6", () => {
  const r = run([site(demoPost), SLUG, "--brand", "field-services"]);
  assert.match(line(r.stdout, "C6"), /^PASS  C6 closing CTA 'Book a demo →' links \/demo  \[\/demo\]/);
});

test("field-services: Book a demo linking elsewhere fails C6", () => {
  const r = run([site(demoPost.replace("](/demo)", "](/pricing)")), SLUG, "--brand", "field-services"]);
  assert.match(line(r.stdout, "C6"), /^FAIL  C6/);
});

test("benjis: Book a demo fails C6", () => {
  const r = run([site(demoPost), SLUG]);
  assert.match(line(r.stdout, "C6"), /^FAIL  C6/);
});

test("banned alt words come from the profile", () => {
  const withCity = POST.replace(/featuredImageAlt: "[^"]*"/, 'featuredImageAlt: "Office lounge in Toronto with a fiddle-leaf fig by the window"');
  assert.match(line(run([site(withCity), SLUG]).stdout, "F6"), /^FAIL/);
  // field-services does not ban city names
  assert.match(line(run([site(withCity), SLUG, "--brand", "field-services"]).stdout, "F6"), /^PASS/);
});

test("--profile-json uses the given profile instead of profile.py", () => {
  const prof = JSON.parse(spawnSync("python3", [path.join(REPO, "content/engine/profile.py"), "field-services"], { encoding: "utf8" }).stdout);
  const f = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "prof.")), "p.json");
  fs.writeFileSync(f, JSON.stringify(prof));
  const r = run([site(demoPost), SLUG, "--profile-json", f]);
  assert.match(line(r.stdout, "C6"), /^PASS  C6 closing CTA 'Book a demo →'/);
});

test("unknown brand is a usage error", () => {
  assert.equal(run([site(POST), SLUG, "--brand", "nope"]).status, 2);
});

test("rendered checks use the profile domain, blog path and sitemap URL", async () => {
  const canon = "https://lobbyleaf.com/blog/" + SLUG;
  const srv = http.createServer((req, res) => {
    if (req.url === `/blog/${SLUG}`) {
      res.end(`<link rel="canonical" href="${canon}"><meta property="og:url" content="${canon}">`);
    } else if (req.url === "/robots.txt") {
      res.end("User-agent: *\nAllow: /\nSitemap: https://lobbyleaf.com/sitemap.xml\n");
    } else res.end("");
  });
  await new Promise((ok) => srv.listen(0, "127.0.0.1", ok));
  const base = `http://127.0.0.1:${srv.address().port}`;
  const r = await new Promise((ok) => {
    const p = spawn("node", [CHECK, site(demoPost), SLUG, "--brand", "field-services", "--base-url", base]);
    let out = "";
    p.stdout.on("data", (d) => (out += d));
    p.on("close", () => ok(out));
  });
  srv.close();
  assert.match(line(r, "R2"), /^PASS  R2 canonical is https:\/\/lobbyleaf\.com\/blog\/<slug>/);
  assert.match(line(r, "R18"), /^PASS  R18 robots.txt points to https:\/\/lobbyleaf\.com\/sitemap\.xml/);
});

// --- #892: --ai-tells (A1-A10) -------------------------------------------------------------------------
const GOLDEN = fs.readFileSync(path.join(HERE, "golden/benjis/check.out"), "utf8");
const FIRST_PARA = "Every January, the same thing happens near the front windows.";
const withBody = (sentence) => POST.replace(FIRST_PARA, `${FIRST_PARA} ${sentence}`);
const benjisProfile = () =>
  JSON.parse(spawnSync("python3", [path.join(REPO, "content/engine/profile.py"), "benjis"], { encoding: "utf8" }).stdout);
const profileFile = (p) => {
  const f = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "prof.")), "p.json");
  fs.writeFileSync(f, JSON.stringify(p));
  return f;
};

test("ai-tells AC 5: without --ai-tells the output is byte-identical to the frozen golden", () => {
  const r = run([site(POST), SLUG]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout, GOLDEN.replace(/exit=0\n$/, ""));
  assert.doesNotMatch(r.stdout, /^WARN/m);
  assert.doesNotMatch(r.stdout, / A1 /);
});

test("ai-tells AC 3/7, #895 AC 5: ten A lines after F10, the fixture's one A3 hit FAILs, exit 1", () => {
  const r = run([site(POST), SLUG, "--ai-tells"]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  const lines = r.stdout.trimEnd().split("\n");
  const f10 = lines.findIndex((l) => l.includes(" F10 "));
  assert.deepEqual(
    lines.slice(f10 + 1, f10 + 11).map((l) => l.split("  ")[1].split(" ")[0]),
    ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A10"],
  );
  assert.match(line(r.stdout, "A3"), /^FAIL  A3 negative parallelism \("not X, it's Y"\)  \[1: "not just a few inches/);
  assert.equal(line(r.stdout, "A1"), "PASS  A1 no AI-favoured words  [0]");
  assert.doesNotMatch(r.stdout, /^WARN/m);
  assert.equal(lines.at(-1), "1 FAIL (32 checks, static only: rerun with --base-url for rendered checks)");
});

test("ai-tells AC 7: an A2 hit fails the run with exit 1", () => {
  const r = run([site(withBody("In summary, water less.")), SLUG, "--ai-tells"]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "A2"), /^FAIL  A2 no stock AI phrases  \[1: "In summary, water less"\]/);
  // #895: the fixture's own A3 hit FAILs too, so the A2 hit makes two
  assert.match(r.stdout.trimEnd().split("\n").at(-1), /^2 FAIL \(32 checks, /);
});

test("#904: two dashes in the body fail A10 under --ai-tells, as they fail C5", () => {
  const r = run([site(withBody("Water weekly — less in winter — then wait.")), SLUG, "--ai-tells"]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "C5"), /^FAIL  C5 /);
  assert.match(line(r.stdout, "A10"), /^FAIL  A10 at most one em\/en dash  \[2: /);
});

test("ai-tells AC 4: ai_tells.allow_words from --profile-json removes an A1 word", () => {
  const post = site(withBody("Light is vital here."));
  const allow = benjisProfile();
  allow.ai_tells = { allow_words: ["vital"] };
  assert.match(line(run([post, SLUG, "--profile-json", profileFile(allow), "--ai-tells"]).stdout, "A1"), /^PASS  A1 /);
  const plain = run([post, SLUG, "--profile-json", profileFile(benjisProfile()), "--ai-tells"]);
  assert.match(line(plain.stdout, "A1"), /^FAIL  A1 no AI-favoured words  \[1: "vital here"\]/);
  assert.equal(plain.status, 1);
});

test("ai-tells AC 4: ai_tells.extra_banned_words from the profile adds an A1 word", () => {
  const extra = benjisProfile();
  extra.ai_tells = { extra_banned_words: ["radiator"] };
  assert.match(line(run([site(POST), SLUG, "--profile-json", profileFile(extra), "--ai-tells"]).stdout, "A1"), /^FAIL  A1 /);
});

test("ai-tells AC 6: an AI word in faq[1].answer fails A1", () => {
  const post = POST.replace('answer: "A 2024 PLOS ONE study', 'answer: "We delve into a 2024 PLOS ONE study');
  assert.notEqual(post, POST);
  assert.match(line(run([site(post), SLUG, "--ai-tells"]).stdout, "A1"), /^FAIL  A1 /);
});

test("ai-tells AC 6: an AI word only in a fenced code block, a link URL or the featuredImage path passes A1", () => {
  const fenced = withBody("\n\n```\nwe delve here\n```\n");
  const link = withBody("See [care](/delve-guide).");
  const image = POST.replace(
    'featuredImage: "/images/blog/winter-dry-air-office-plants.jpg"',
    'featuredImage: "/images/blog/delve-tapestry.jpg"',
  );
  assert.notEqual(image, POST);
  for (const post of [fenced, link, image]) {
    assert.match(line(run([site(post), SLUG, "--ai-tells"]).stdout, "A1"), /^PASS  A1 /);
  }
});

test("ai-tells AC 16: a wrong-typed ai_tells value is reported (route, release, environment) and exits 2", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "ai-tells-err."));
  const sink = path.join(tmp, "sink.jsonl");
  const bad = benjisProfile();
  bad.ai_tells = { allow_words: "x" };
  const r = run([site(POST), SLUG, "--profile-json", profileFile(bad), "--ai-tells"], {
    REPORT_ERROR_SINK: sink,
    HOME: tmp,
  });
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /ai_tells\.allow_words/);
  const events = fs.readFileSync(sink, "utf8").trim().split("\n").map((l) => JSON.parse(l).event);
  assert.equal(events.length, 1);
  assert.equal(events[0].tags.route, "check.mjs");
  assert.equal(events[0].tags.brand, "benjis");
  assert.ok(events[0].release && events[0].release !== "unknown", events[0].release);
  assert.ok(events[0].environment);
  assert.match(events[0].message.formatted, /ai_tells\.allow_words: must be a list of non-empty strings/);
});

test("ai-tells AC 16: a content FAIL is not reported", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "ai-tells-err."));
  const sink = path.join(tmp, "sink.jsonl");
  const r = run([site(withBody("In summary, water less.")), SLUG, "--ai-tells"], { REPORT_ERROR_SINK: sink, HOME: tmp });
  assert.equal(r.status, 1);
  assert.equal(fs.existsSync(sink), false);
});

test("ai-tells: without --ai-tells a broken ai_tells value is ignored (default path untouched)", () => {
  const bad = benjisProfile();
  bad.ai_tells = { allow_words: "x" };
  const r = run([site(POST), SLUG, "--profile-json", profileFile(bad)]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout, GOLDEN.replace(/exit=0\n$/, ""));
});
