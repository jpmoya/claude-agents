#!/usr/bin/env node
// SEO/AEO/GEO checker for one blog post of one brand profile. Read-only: it never edits a file.
// Usage: node check.mjs <site-dir> <slug> [--brand <b> | --profile-json <file>] [--ai-tells] [--base-url http://localhost:3000] [--live]
//   the brand profile (content/engine/profile.py <b>; default content/brands/DEFAULT) gives the domain, blog path,
//   posts dir, CTA pattern, banned alt-text words, sitemap URL and the post-date timezone;
//   static checks always run (frontmatter, copy, files);
//   --base-url adds rendered checks (canonical, social tags, JSON-LD, robots.txt, llms.txt, sitemap);
//   --live curls every internal link on the profile's domain (200, no redirect);
//   --ai-tells adds the A1-A9 wording checks (ai-tells.mjs) after F10, with the profile's optional
//   ai_tells.extra_banned_words / ai_tells.allow_words. A check may print WARN, which never fails the run.
// Exit 0 = every check passed, 1 = at least one FAIL, 2 = usage/tooling error (an --ai-tells error is also
// reported through content/engine/report_error.py).
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const [siteDir, slug] = args;
if (!siteDir || !slug || siteDir.startsWith("--") || slug.startsWith("--")) {
  console.error("usage: node check.mjs <site-dir> <slug> [--brand <b> | --profile-json <file>] [--ai-tells] [--base-url URL] [--live]");
  process.exit(2);
}
const opt = (name) => {
  const i = args.indexOf(name);
  return i === -1 ? undefined : args[i + 1];
};
const baseUrl = opt("--base-url")?.replace(/\/$/, "");
const live = args.includes("--live");
const aiTells = args.includes("--ai-tells");
const ENGINE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../content/engine");

function loadProfile() {
  const file = opt("--profile-json");
  if (file) return JSON.parse(fs.readFileSync(file, "utf8"));
  const engine = path.join(ENGINE, "profile.py");
  const brand = opt("--brand");
  const r = spawnSync("python3", ["-I", engine, ...(brand ? [brand] : [])], { encoding: "utf8" });
  if (r.status !== 0) {
    console.error(`cannot load the brand profile: ${(r.stderr || r.error?.message || "").trim()}`);
    process.exit(2);
  }
  return JSON.parse(r.stdout);
}
let P;
try {
  P = loadProfile();
} catch (e) {
  console.error(`cannot load the brand profile: ${e.message}`);
  process.exit(2);
}
const reEscape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const SITE = P.domain;
const BLOG = P.blog_path === "/" ? "" : P.blog_path;
const SITEMAP = P.derived?.sitemap_url || `${SITE}/sitemap.xml`;
const IMAGES = reEscape(P.derived?.images_url_path || "/images/blog");
const POST_TZ = P.timezones.post_date;
const POST_TZ_LABEL = POST_TZ.split("/").pop().replace(/_/g, " ");
const SEARCH_BOTS = ["*", "Googlebot", "Bingbot", "OAI-SearchBot", "ChatGPT-User", "PerplexityBot", "Claude-SearchBot", "Claude-User"];

const results = [];
const check = (id, ok, detail = "") => results.push({ id, status: ok ? "PASS" : "FAIL", detail });

const requireSite = createRequire(path.join(path.resolve(siteDir), "package.json"));
let matter;
try {
  matter = requireSite("gray-matter");
} catch {
  console.error("gray-matter not found: run npm ci in the site repo first");
  process.exit(2);
}

const file = path.join(siteDir, P.site.posts_dir, `${slug}.mdx`);
if (!fs.existsSync(file)) {
  console.error(`no post at ${file}`);
  process.exit(2);
}
const raw = fs.readFileSync(file, "utf8");
const { data: fm, content: body } = matter(raw);
const today = new Date().toLocaleDateString("en-CA", { timeZone: POST_TZ });
const sentences = (s) => (s || "").split(/(?<=[.!?])\s+/).filter((x) => x.trim()).length;

// --- Copy ---------------------------------------------------------------------------------------
const title = String(fm.title || "");
check("C1 title 20-60 chars", title.length >= 20 && title.length <= 60, `${title.length}: ${title}`);
const desc = String(fm.description || "");
check("C2 description 150-160 chars", desc.length >= 150 && desc.length <= 160, `${desc.length}`);
const h2s = [...body.matchAll(/^## (.+)$/gm)].map((m) => m[1].trim());
check("C3 4-6 H2 sections", h2s.length >= 4 && h2s.length <= 6, `${h2s.length}`);
const notQuestions = h2s.filter((h) => !h.endsWith("?"));
check("C4 every H2 is a question", notQuestions.length === 0, notQuestions.join(" | "));
const dashes = (raw.match(/[—–]/g) || []).length;
check("C5 at most one em/en dash in the file", dashes <= 1, `${dashes}`);
const ctaPath = P.cta.path;
const cta = body.match(new RegExp(`\\[${P.cta.text_pattern}\\]\\((${ctaPath ? reEscape(ctaPath) : "\\/[^)\\s]+"})\\)`));
const ctaLabel = P.cta.label.replace(/\[[^\]]*\]/g, "X");
check(`C6 closing CTA '${ctaLabel}' links ${ctaPath || "an internal path"}`, cta, cta ? cta[1] : "missing");
const internal = [...new Set([...body.matchAll(/\]\((\/[^)\s#]*)/g)].map((m) => m[1]))];
check("C7 at least one internal link besides the CTA", internal.filter((p) => !cta || p !== cta[1]).length >= 1, internal.join(" "));

// --- Frontmatter / schema inputs ------------------------------------------------------------------
for (const k of ["title", "description", "date", "category", "author", "featuredImage"]) {
  check(`F1 frontmatter has ${k}`, fm[k]);
}
const date = String(fm.date || "");
const modified = String(fm.dateModified || "");
check(`F2 date is today or earlier (${POST_TZ_LABEL})`, date && date <= today, date);
check("F3 dateModified set, >= date, <= today", modified && modified >= date && modified <= today, modified || "missing");
const img = String(fm.featuredImage || "");
check("F4 featuredImage file exists under public/", img && fs.existsSync(path.join(siteDir, "public", img)), img);
const alt = String(fm.featuredImageAlt || "");
check("F5 featuredImageAlt 20-150 chars", alt.length >= 20 && alt.length <= 150, `${alt.length}`);
const banned = new RegExp(`\\b(${P.alt_text.banned_words.map(reEscape).join("|")})\\b`, "i");
check("F6 alt text names no brand, client, city or 'our'", alt && !banned.test(alt), alt);
const sa = String(fm.shortAnswer || "");
check("F7 shortAnswer is 2-3 sentences, <= 320 chars", sentences(sa) >= 2 && sentences(sa) <= 3 && sa.length <= 320, `${sentences(sa)} sentences, ${sa.length} chars`);
const faq = Array.isArray(fm.faq) ? fm.faq : [];
check("F8 faq has 2-3 items", faq.length >= 2 && faq.length <= 3, `${faq.length}`);
check("F9 every faq question ends in '?' and has an answer", faq.length && faq.every((q) => String(q.question || "").endsWith("?") && String(q.answer || "").trim()), "");
check("F10 no em/en dash in frontmatter text", !/[—–]/.test(JSON.stringify(fm)), "");

// --- AI tells (--ai-tells only) -------------------------------------------------------------------------
// ai_tells.* reach check.mjs unvalidated through --profile-json, so they are checked here as profile.py does.
function aiTellsOptions(p) {
  if (!("ai_tells" in p)) return {};
  const at = p.ai_tells;
  if (!at || typeof at !== "object" || Array.isArray(at)) throw new Error("ai_tells: must be a mapping");
  const list = (key) => {
    if (!(key in at)) return [];
    const v = at[key];
    if (!Array.isArray(v) || !v.every((w) => typeof w === "string" && w.trim())) {
      throw new Error(`ai_tells.${key}: must be a list of non-empty strings`);
    }
    return v;
  };
  return { extraBannedWords: list("extra_banned_words"), allowWords: list("allow_words") };
}

async function aiTellsChecks() {
  try {
    const { analyse, prepare, formatDetail } = await import(new URL("./ai-tells.mjs", import.meta.url));
    const options = aiTellsOptions(P);
    for (const c of analyse(prepare(fm, body), options).checks) {
      results.push({ id: c.label, status: c.status, detail: formatDetail(c) });
    }
  } catch (e) {
    // a tooling error, never a content result: report it (Sentry + Slack, error text and brand only) and stop
    const message = `ai-tells check failed: ${e?.message || e}`;
    console.error(message);
    const brand = opt("--brand") || P.brand || "unknown";
    spawnSync("python3", ["-I", path.join(ENGINE, "report_error.py"), "--route", "check.mjs", "--brand", brand, "--message", message],
      { encoding: "utf8", stdio: ["ignore", "ignore", "inherit"] });
    process.exit(2);
  }
}
if (aiTells) await aiTellsChecks();

// --- Rendered output -------------------------------------------------------------------------------
async function get(url) {
  const r = await fetch(url, { redirect: "manual" });
  return { status: r.status, text: await r.text(), location: r.headers.get("location") };
}
const meta = (html, attr, name) => {
  const re = new RegExp(`<meta[^>]*${attr}="${name}"[^>]*content="([^"]*)"`, "i");
  const re2 = new RegExp(`<meta[^>]*content="([^"]*)"[^>]*${attr}="${name}"`, "i");
  return (html.match(re) || html.match(re2) || [])[1];
};
const decode = (s) => (s || "").replace(/&amp;/g, "&").replace(/&#x27;|&#39;/g, "'").replace(/&quot;/g, '"');

function robotsGroups(txt) {
  const groups = [];
  let cur = null;
  let lastWasAgent = false;
  for (const line of txt.split("\n")) {
    const m = line.replace(/#.*/, "").trim().match(/^([A-Za-z-]+):\s*(.*)$/);
    if (!m) continue;
    const key = m[1].toLowerCase();
    if (key === "user-agent") {
      if (!lastWasAgent) groups.push((cur = { agents: [], disallow: [] }));
      cur.agents.push(m[2]);
      lastWasAgent = true;
    } else {
      lastWasAgent = false;
      if (key === "disallow" && cur) cur.disallow.push(m[2]);
    }
  }
  return groups;
}

async function rendered() {
  const url = `${SITE}${BLOG}/${slug}`;
  const page = await get(`${baseUrl}${BLOG}/${slug}`);
  check("R1 post page returns 200", page.status === 200, `${page.status}`);
  const html = page.text;
  const canon = (html.match(/<link[^>]*rel="canonical"[^>]*href="([^"]*)"/i) || [])[1];
  check(`R2 canonical is ${SITE}${BLOG}/<slug>`, canon === url, canon || "missing");
  check("R3 og:url matches canonical", meta(html, "property", "og:url") === url, meta(html, "property", "og:url"));
  check("R4 og:type article", meta(html, "property", "og:type") === "article");
  const ogImg = meta(html, "property", "og:image");
  check("R5 og:image is absolute https", /^https:\/\//.test(ogImg || ""), ogImg);
  check("R6 og:image:alt equals featuredImageAlt", decode(meta(html, "property", "og:image:alt")) === alt, decode(meta(html, "property", "og:image:alt")));
  check("R7 article:modified_time equals dateModified", (meta(html, "property", "article:modified_time") || "").startsWith(modified), meta(html, "property", "article:modified_time"));
  check("R8 twitter:card summary_large_image", meta(html, "name", "twitter:card") === "summary_large_image");
  check("R9 twitter:image set", /^https:\/\//.test(meta(html, "name", "twitter:image") || ""));
  const ldRaw = [...html.matchAll(/<script type="application\/ld\+json"[^>]*>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
  let graph = [];
  try {
    graph = ldRaw.flatMap((s) => JSON.parse(s)["@graph"] || [JSON.parse(s)]);
    check("R10 JSON-LD parses", ldRaw.length > 0, `${ldRaw.length} block(s)`);
  } catch (e) {
    check("R10 JSON-LD parses", false, e.message);
  }
  const byType = (t) => graph.find((n) => n["@type"] === t);
  const article = byType("Article");
  check("R11 Article node with url, dateModified, image", article && article.url === url && article.dateModified === modified && article.image, "");
  check("R12 BreadcrumbList node ends at the post", byType("BreadcrumbList")?.itemListElement?.at(-1)?.item === url);
  check("R13 Organization node", byType("Organization"));
  const faqNode = byType("FAQPage");
  check("R14 FAQPage has one Question per faq item", faqNode && faqNode.mainEntity?.length === faq.length, `${faqNode?.mainEntity?.length ?? 0} vs ${faq.length}`);
  check("R15 hero <img> alt equals featuredImageAlt", decode((html.match(new RegExp(`<img[^>]*src="[^"]*${IMAGES}/[^"]*"[^>]*alt="([^"]*)"`)) || html.match(new RegExp(`<img[^>]*alt="([^"]*)"[^>]*src="[^"]*${IMAGES}/`)) || [])[1]) === alt);
  check("R16 short answer rendered on the page", sa && html.includes("Short answer"));

  const robots = await get(`${baseUrl}/robots.txt`);
  const groups = robotsGroups(robots.text);
  const blocked = SEARCH_BOTS.filter((bot) => groups.some((g) => g.agents.some((a) => a.toLowerCase() === bot.toLowerCase()) && g.disallow.includes("/")));
  check("R17 robots.txt blocks no search/answer bot or '*' from /", robots.status === 200 && blocked.length === 0, blocked.join(" "));
  check(`R18 robots.txt points to ${SITEMAP}`, new RegExp(`Sitemap:\\s*${reEscape(SITEMAP)}`, "i").test(robots.text));
  const llms = await get(`${baseUrl}/llms.txt`);
  check("R19 llms.txt lists the post", llms.status === 200 && llms.text.includes(`${BLOG}/${slug})`));
  const sm = await get(`${baseUrl}/sitemap.xml`);
  const entry = (sm.text.match(new RegExp(`<url>(?:(?!</url>)[\\s\\S])*?${reEscape(BLOG)}/${slug}</loc>[\\s\\S]*?</url>`)) || [])[0] || "";
  check("R20 sitemap lists the post with lastmod = dateModified", entry.includes(`<lastmod>${modified}`), (entry.match(/<lastmod>([^<]*)/) || [])[1] || "missing");
}

async function liveLinks() {
  for (const p of internal) {
    const r = await fetch(`${SITE}${p}`, { redirect: "manual" });
    check(`L1 ${p} returns 200 with no redirect`, r.status === 200, `${r.status} ${r.headers.get("location") || ""}`);
  }
}

if (baseUrl) await rendered();
if (live) await liveLinks();

let fails = 0;
let warns = 0;
for (const r of results) {
  if (r.status === "FAIL") fails++;
  if (r.status === "WARN") warns++;
  console.log(`${r.status}  ${r.id}${r.detail ? `  [${r.detail}]` : ""}`);
}
console.log(`${fails === 0 ? "ALL PASS" : `${fails} FAIL`} (${results.length} checks${warns ? `, ${warns} WARN` : ""}${baseUrl ? "" : ", static only: rerun with --base-url for rendered checks"})`);
process.exit(fails ? 1 : 0);
