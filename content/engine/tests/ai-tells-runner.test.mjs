// #895: the writer's AI-tells runner, skills/ai-tells/check.mjs (A1-A10 from blog-seo-aeo/ai-tells.mjs on a draft
// .mdx/.md, a plain text file or a page URL). No network: URLs are served by a node:http server on 127.0.0.1.
// Run: CHECK_NODE_MODULES=<node_modules with gray-matter> node --test content/engine/tests/ai-tells-runner.test.mjs
//      (gray-matter is only for the parity test, which runs blog-seo-aeo/check.mjs)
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
const RUNNER = path.join(REPO, "skills/ai-tells/check.mjs");
const CHECK = path.join(REPO, "skills/blog-seo-aeo/check.mjs");
const FX = path.join(HERE, "fixtures/ai-tells");
const NM = process.env.CHECK_NODE_MODULES;
if (!NM) throw new Error("set CHECK_NODE_MODULES to a node_modules dir holding gray-matter");

const tmpDir = () => fs.mkdtempSync(path.join(os.tmpdir(), "ai-tells-runner."));
// a run that may report an error: the event goes to a temp sink and the Slack rate-limit stamp to a temp HOME
const isolated = () => {
  const tmp = tmpDir();
  return { REPORT_ERROR_SINK: path.join(tmp, "sink.jsonl"), HOME: tmp };
};
const run = (args, env = {}) =>
  spawnSync("node", [RUNNER, ...args], { encoding: "utf8", env: { ...process.env, ...env } });
// async spawn: the in-process http server must keep answering while the runner fetches
const runAsync = (args, env = {}) =>
  new Promise((ok) => {
    const p = spawn("node", [RUNNER, ...args], { env: { ...process.env, ...env } });
    let stdout = "";
    let stderr = "";
    p.stdout.on("data", (d) => (stdout += d));
    p.stderr.on("data", (d) => (stderr += d));
    p.on("close", (status) => ok({ status, stdout, stderr }));
  });
const line = (out, id) => out.split("\n").find((l) => l.includes(`  ${id} `)) || "";
const last = (out) => out.trimEnd().split("\n").at(-1);
const aLines = (out) => out.split("\n").filter((l) => /^(PASS|FAIL|WARN)  A\d+ /.test(l));
const profile = (brand) =>
  JSON.parse(spawnSync("python3", ["-I", path.join(REPO, "content/engine/profile.py"), brand], { encoding: "utf8" }).stdout);
const profileFile = (p) => {
  const f = path.join(tmpDir(), "p.json");
  fs.writeFileSync(f, JSON.stringify(p));
  return f;
};
const events = (sink) =>
  fs.existsSync(sink) ? fs.readFileSync(sink, "utf8").trim().split("\n").map((l) => JSON.parse(l).event) : [];

// #904: pages whose <main> carries dashes (literal and entity); the <header> dashes are outside the scanned part
const DASH_PAGES = {
  "/one-entity": "<p>Wait 5&ndash;7 days.</p><script>var a = '— —';</script>",
  "/literal": "<p>Water weekly — less in winter.</p><p>Wait 5–7 days.</p>",
  "/named": "<p>Water weekly &mdash; less in winter.</p><p>Wait 5&ndash;7 days.</p>",
  "/numeric": "<p>Water weekly &#8212; less in winter.</p><p>Wait 5&#x2013;7 days.</p>",
  "/mixed": "<h2>Why water — and when?</h2><p>Wait 5&#8211;7 days.</p>",
};

async function withServer(fn) {
  const page = fs.readFileSync(path.join(FX, "page.html"), "utf8");
  const srv = http.createServer((req, res) => {
    if (req.url.split("?")[0] === "/guide") {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end(page);
    } else if (req.url in DASH_PAGES) {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end(`<html><body><header>a — b — c</header><main>${DASH_PAGES[req.url]}</main></body></html>`);
    } else if (req.url === "/moved") {
      res.writeHead(301, { location: "/guide" });
      res.end();
    } else {
      res.writeHead(404);
      res.end("not found");
    }
  });
  await new Promise((ok) => srv.listen(0, "127.0.0.1", ok));
  try {
    return await fn(`http://127.0.0.1:${srv.address().port}`);
  } finally {
    srv.close();
  }
}

// --- AC 14: exit codes on files ------------------------------------------------------------------------------------
test("AC 14: dirty.mdx FAILs A1 and A4 only, summary '2 FAIL (10 checks)', exit 1", () => {
  const r = run([path.join(FX, "dirty.mdx")]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.equal(aLines(r.stdout).length, 10, r.stdout);
  assert.match(line(r.stdout, "A1"), /^FAIL  A1 no AI-favoured words  \[1: "robust plant can wait"\]$/);
  assert.match(line(r.stdout, "A4"), /^FAIL  A4 /);
  assert.equal(aLines(r.stdout).filter((l) => l.startsWith("FAIL")).length, 2, r.stdout);
  assert.equal(last(r.stdout), "2 FAIL (10 checks)");
});

test("AC 14: clean.mdx passes every check, summary 'ALL PASS (10 checks)', exit 0", () => {
  const r = run([path.join(FX, "clean.mdx")]);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.deepEqual(aLines(r.stdout).map((l) => l.slice(0, 4)), Array(10).fill("PASS"));
  assert.equal(last(r.stdout), "ALL PASS (10 checks)");
});

test("AC 14: the frontmatter fields are scanned (an A1 word only in the title FAILs)", () => {
  const f = path.join(tmpDir(), "title.mdx");
  fs.writeFileSync(f, fs.readFileSync(path.join(FX, "clean.mdx"), "utf8").replace('title: "How often', 'title: "Pivotal: how often'));
  const r = run([f]);
  assert.equal(r.status, 1, r.stdout);
  assert.match(line(r.stdout, "A1"), /^FAIL  A1 no AI-favoured words  \[1: "Pivotal/);
});

test("AC 14: dirty.txt FAILs A5 and A8, exit 1", () => {
  const r = run([path.join(FX, "dirty.txt")]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "A5"), /^FAIL  A5 transition openers \(Additionally, Moreover\.\.\.\)  \[1: "Moreover, their leaves stay"\]$/);
  assert.match(line(r.stdout, "A8"), /^FAIL  A8 no Title Case headings  \[1: "Why Office Plants Need Light"\]$/);
  assert.equal(last(r.stdout), "2 FAIL (10 checks)");
});

test("AC 14: clean.txt passes, exit 0", () => {
  const r = run([path.join(FX, "clean.txt")]);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(last(r.stdout), "ALL PASS (10 checks)");
});

// --- AC 15: URL input ----------------------------------------------------------------------------------------------
test("AC 15: page URL FAILs A2, A8 and A9; the 'delve' in <script> and text outside <main> are ignored", async () => {
  const r = await withServer((base) => runAsync([`${base}/guide`]));
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "A1"), /^PASS  A1 no AI-favoured words  \[0\]$/);
  assert.match(line(r.stdout, "A2"), /^FAIL  A2 no stock AI phrases  \[1: "When it comes to light/);
  assert.match(line(r.stdout, "A8"), /^FAIL  A8 no Title Case headings  \[1: "Why Office Plants Need Light"\]$/);
  assert.match(line(r.stdout, "A9"), /^FAIL  A9 "\*\*Label:\*\* text" bullet runs  \[4: "- \*\*Cost:\*\*" \| "- \*\*Light:\*\*" \| "- \*\*Water:\*\*"\]$/);
  assert.equal(last(r.stdout), "3 FAIL (10 checks)");
});

test("AC 15: a redirect is followed", async () => {
  const r = await withServer((base) => runAsync([`${base}/moved`]));
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "A2"), /^FAIL  A2 /);
});

test("AC 15: a 404 URL is a tooling error, exit 2", async () => {
  const r = await withServer((base) => runAsync([`${base}/missing`], isolated()));
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /404/);
  assert.equal(r.stdout, "");
});

// --- #904: A10 in URL mode and on files ----------------------------------------------------------------------------
test("#904 URL: one entity dash is counted and PASSes; dashes outside <main> and in <script> are ignored", async () => {
  const r = await withServer((base) => runAsync([`${base}/one-entity`]));
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(line(r.stdout, "A10"), 'PASS  A10 at most one em/en dash  [1: "–7 days"]');
});

for (const route of ["/literal", "/named", "/numeric", "/mixed"]) {
  test(`#904 URL: two dashes on ${route} FAIL A10 only`, async () => {
    const r = await withServer((base) => runAsync([`${base}${route}`]));
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(line(r.stdout, "A10"), /^FAIL  A10 at most one em\/en dash  \[2: /);
    assert.equal(last(r.stdout), "1 FAIL (10 checks)");
  });
}

test("#904: a draft and a text file with two dashes FAIL A10, exit 1", () => {
  const dir = tmpDir();
  const mdx = path.join(dir, "dashes.mdx");
  fs.writeFileSync(mdx, fs.readFileSync(path.join(FX, "clean.mdx"), "utf8") + "\nWait a week — or two — first.\n");
  const txt = path.join(dir, "dashes.txt");
  fs.writeFileSync(txt, fs.readFileSync(path.join(FX, "clean.txt"), "utf8") + "\nWait 5–7 days — then water.\n");
  for (const f of [mdx, txt]) {
    const r = run([f]);
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(line(r.stdout, "A10"), /^FAIL  A10 at most one em\/en dash  \[2: /, f);
    assert.equal(last(r.stdout), "1 FAIL (10 checks)", f);
  }
});

// --- AC 16: --brand / --profile-json --------------------------------------------------------------------------------
test("AC 16: ai_tells.allow_words [robust] from --profile-json clears A1 on dirty.mdx, A4 still FAILs", () => {
  const p = profile("benjis");
  p.ai_tells = { allow_words: ["robust"] };
  const r = run([path.join(FX, "dirty.mdx"), "--profile-json", profileFile(p)]);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(line(r.stdout, "A1"), /^PASS  A1 /);
  assert.match(line(r.stdout, "A4"), /^FAIL  A4 /);
  assert.equal(last(r.stdout), "1 FAIL (10 checks)");
});

test("AC 16: --brand loads the profile through profile.py; an unknown brand exits 2", () => {
  const ok = run([path.join(FX, "clean.mdx"), "--brand", "benjis"]);
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  const bad = run([path.join(FX, "clean.mdx"), "--brand", "nope"], isolated());
  assert.equal(bad.status, 2, bad.stdout + bad.stderr);
  assert.match(bad.stderr, /profile/);
});

// --- AC 17: parity with blog-seo-aeo/check.mjs --ai-tells -----------------------------------------------------------
for (const [brand, rel, slug] of [
  ["benjis", "fixtures/benjis/site/content/blog/winter-dry-air-office-plants.mdx", "winter-dry-air-office-plants"],
  ["field-services", "fixtures/field-services/site/content/blog/fs-demo-fixture-post.mdx", "fs-demo-fixture-post"],
]) {
  test(`AC 17: ${brand} fixture post: every A line equals blog-seo-aeo/check.mjs --ai-tells`, () => {
    const prof = profile(brand);
    const pf = profileFile(prof);
    const site = tmpDir();
    fs.mkdirSync(path.join(site, prof.site.posts_dir), { recursive: true });
    fs.copyFileSync(path.join(HERE, rel), path.join(site, prof.site.posts_dir, `${slug}.mdx`));
    fs.symlinkSync(NM, path.join(site, "node_modules"));
    const ref = spawnSync("node", [CHECK, site, slug, "--profile-json", pf, "--ai-tells"], { encoding: "utf8" });
    const mine = run([path.join(HERE, rel), "--profile-json", pf]);
    assert.equal(aLines(ref.stdout).length, 10, ref.stdout + ref.stderr);
    assert.deepEqual(aLines(mine.stdout), aLines(ref.stdout));
    assert.match(line(mine.stdout, "A3"), /^FAIL  A3 /, "the fixture's one A3 hit");
  });
}

// --- AC 18: usage and tooling errors --------------------------------------------------------------------------------
test("AC 18: bad-frontmatter.mdx (invalid YAML) exits 2", () => {
  const r = run([path.join(FX, "bad-frontmatter.mdx")], isolated());
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /frontmatter/i);
  assert.equal(r.stdout, "");
});

test("AC 18: a missing file exits 2 with a usage message on stderr", () => {
  const r = run([path.join(tmpDir(), "nope.mdx")], isolated());
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /^usage: node check\.mjs <file\|url> \[--brand <b> \| --profile-json <file>\]$/m);
});

test("AC 18: no argument and an unknown flag are usage errors, exit 2", () => {
  for (const args of [[], ["--brand", "benjis"], [path.join(FX, "clean.mdx"), "--nope"], [path.join(FX, "clean.mdx"), "--brand"]]) {
    const r = run(args, isolated());
    assert.equal(r.status, 2, `${args}: ${r.stdout}${r.stderr}`);
    assert.match(r.stderr, /^usage: /m, String(args));
  }
});

test("AC 18: a wrong-typed ai_tells value exits 2", () => {
  const p = profile("benjis");
  p.ai_tells = { allow_words: "robust" };
  const r = run([path.join(FX, "clean.mdx"), "--profile-json", profileFile(p)], isolated());
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /ai_tells\.allow_words: must be a list of non-empty strings/);
});

// --- AC 22-24: tooling errors are captured, content FAILs are not ----------------------------------------------------
const assertOneEvent = (sink, brand) => {
  const ev = events(sink);
  assert.equal(ev.length, 1, JSON.stringify(ev));
  const e = ev[0];
  assert.equal(e.tags.route, "ai-tells/check.mjs");
  assert.equal(e.tags.brand, brand);
  assert.ok(e.tags.release && e.tags.release !== "unknown" && !/^v\d/.test(e.tags.release), e.tags.release);
  assert.equal(e.release, e.tags.release);
  assert.ok(e.tags.environment && e.environment === e.tags.environment);
  return e.message.formatted;
};

test("AC 24: bad-frontmatter.mdx appends one event (route, release, environment); message has kind, no path", () => {
  const tmp = tmpDir();
  const sink = path.join(tmp, "sink.jsonl");
  const r = run([path.join(FX, "bad-frontmatter.mdx"), "--brand", "benjis"], { REPORT_ERROR_SINK: sink, HOME: tmp });
  assert.equal(r.status, 2, r.stdout + r.stderr);
  const msg = assertOneEvent(sink, "benjis");
  assert.match(msg, /\bmdx\b/);
  assert.match(msg, /frontmatter/i);
  assert.ok(!msg.includes(FX) && !msg.includes("bad-frontmatter"), msg);
});

test("AC 23/24: the 404 URL appends one event with the host only, never the path or query string", async () => {
  const tmp = tmpDir();
  const sink = path.join(tmp, "sink.jsonl");
  let host;
  const r = await withServer((base) => {
    host = new URL(base).host;
    return runAsync([`${base}/missing-page?token=s3cretvalue&email=x`], { REPORT_ERROR_SINK: sink, HOME: tmp });
  });
  assert.equal(r.status, 2, r.stdout + r.stderr);
  const msg = assertOneEvent(sink, "unknown");
  assert.match(msg, /\burl\b/);
  assert.match(msg, /404/);
  assert.ok(msg.includes(host), msg);
  for (const s of ["s3cretvalue", "token", "missing-page", "email"]) assert.ok(!msg.includes(s), `${s} in ${msg}`);
});

test("AC 24: a missing file and a bad ai_tells value are each captured once", () => {
  const tmp = tmpDir();
  const sink = path.join(tmp, "sink.jsonl");
  run([path.join(tmp, "nope.txt")], { REPORT_ERROR_SINK: sink, HOME: tmp });
  assert.match(assertOneEvent(sink, "unknown"), /\btxt\b/);
  assert.ok(!events(sink)[0].message.formatted.includes(tmp));
  const sink2 = path.join(tmp, "sink2.jsonl");
  const p = profile("field-services");
  p.ai_tells = { extra_banned_words: [""] };
  run([path.join(FX, "clean.mdx"), "--profile-json", profileFile(p)], { REPORT_ERROR_SINK: sink2, HOME: tmp });
  assert.match(assertOneEvent(sink2, "field-services"), /ai_tells\.extra_banned_words/);
});

test("AC 24: a content FAIL (dirty.mdx) and a clean run append nothing", () => {
  const tmp = tmpDir();
  const sink = path.join(tmp, "sink.jsonl");
  assert.equal(run([path.join(FX, "dirty.mdx"), "--brand", "benjis"], { REPORT_ERROR_SINK: sink, HOME: tmp }).status, 1);
  assert.equal(run([path.join(FX, "clean.txt")], { REPORT_ERROR_SINK: sink, HOME: tmp }).status, 0);
  assert.equal(fs.existsSync(sink), false);
});

test("usage errors are not captured (nothing to report)", () => {
  const tmp = tmpDir();
  const sink = path.join(tmp, "sink.jsonl");
  assert.equal(run([], { REPORT_ERROR_SINK: sink, HOME: tmp }).status, 2);
  assert.equal(fs.existsSync(sink), false);
});

// --- code review on #896 ---------------------------------------------------------------------------------------------
test("frontmatter YAML that is not valid JSON (title: .nan) is a tooling error: exit 2, captured once", () => {
  const env = isolated();
  const f = path.join(tmpDir(), "nan.mdx");
  fs.writeFileSync(f, fs.readFileSync(path.join(FX, "clean.mdx"), "utf8").replace(/^title: .*$/m, "title: .nan"));
  const r = run([f, "--brand", "benjis"], env);
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.equal(r.stdout, "");
  assert.match(r.stderr, /frontmatter/i);
  assert.doesNotMatch(r.stderr, /at JSON\.parse|SyntaxError: Unexpected token/, "no uncaught exception");
  assert.match(assertOneEvent(env.REPORT_ERROR_SINK, "benjis"), /frontmatter YAML: ValueError: .*\bnan\b/);
});

test("a fetch error prints the URL's host only on stderr, never its user:password part or path", async () => {
  const env = isolated();
  let host;
  const r = await withServer((base) => {
    host = new URL(base).host;
    return runAsync([base.replace("http://", "http://someuser:s3cretpw@") + "/guide?key=qv4lue"], env);
  });
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.ok(r.stderr.includes(host), r.stderr);
  for (const s of ["someuser", "s3cretpw", "/guide", "qv4lue"]) assert.ok(!r.stderr.includes(s), `${s} in ${r.stderr}`);
  const msg = assertOneEvent(env.REPORT_ERROR_SINK, "unknown");
  for (const s of ["someuser", "s3cretpw", "/guide", "qv4lue"]) assert.ok(!msg.includes(s), `${s} in ${msg}`);
});

test("a non-2xx URL prints the host only on stderr, not the path or query string", async () => {
  const r = await withServer((base) => runAsync([`${base}/missing-page?key=qv4lue`], isolated()));
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /HTTP 404/);
  for (const s of ["missing-page", "qv4lue"]) assert.ok(!r.stderr.includes(s), `${s} in ${r.stderr}`);
});
