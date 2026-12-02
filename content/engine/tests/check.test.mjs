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
  const canon = "https://fieldservices.invalid/blog/" + SLUG;
  const srv = http.createServer((req, res) => {
    if (req.url === `/blog/${SLUG}`) {
      res.end(`<link rel="canonical" href="${canon}"><meta property="og:url" content="${canon}">`);
    } else if (req.url === "/robots.txt") {
      res.end("User-agent: *\nAllow: /\nSitemap: https://fieldservices.invalid/sitemap.xml\n");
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
  assert.match(line(r, "R2"), /^PASS  R2 canonical is https:\/\/fieldservices\.invalid\/blog\/<slug>/);
  assert.match(line(r, "R18"), /^PASS  R18 robots.txt points to https:\/\/fieldservices\.invalid\/sitemap\.xml/);
});
