#!/usr/bin/env node
// SEO/AEO/GEO checker for one Benji's blog post. Read-only: it never edits a file.
// Usage: node check.mjs <site-dir> <slug> [--base-url http://localhost:3000] [--live]
//   static checks always run (frontmatter, copy, files);
//   --base-url adds rendered checks (canonical, social tags, JSON-LD, robots.txt, llms.txt, sitemap);
//   --live curls every internal link on https://www.benjis.com (200, no redirect).
// Exit 0 = every check passed, 1 = at least one FAIL, 2 = usage/tooling error.
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const args = process.argv.slice(2);
const [siteDir, slug] = args;
if (!siteDir || !slug) {
  console.error("usage: node check.mjs <site-dir> <slug> [--base-url URL] [--live]");
  process.exit(2);
}
const opt = (name) => {
  const i = args.indexOf(name);
  return i === -1 ? undefined : args[i + 1];
};
const baseUrl = opt("--base-url")?.replace(/\/$/, "");
const live = args.includes("--live");
const SITE = "https://www.benjis.com";
const SEARCH_BOTS = ["*", "Googlebot", "Bingbot", "OAI-SearchBot", "ChatGPT-User", "PerplexityBot", "Claude-SearchBot", "Claude-User"];

const results = [];
const check = (id, ok, detail = "") => results.push({ id, ok: Boolean(ok), detail });

const requireSite = createRequire(path.join(path.resolve(siteDir), "package.json"));
let matter;
try {
  matter = requireSite("gray-matter");
} catch {
  console.error("gray-matter not found: run npm ci in the site repo first");
  process.exit(2);
}

const file = path.join(siteDir, "content/blog", `${slug}.mdx`);
if (!fs.existsSync(file)) {
  console.error(`no post at ${file}`);
  process.exit(2);
}
const raw = fs.readFileSync(file, "utf8");
const { data: fm, content: body } = matter(raw);
const today = new Date().toLocaleDateString("en-CA", { timeZone: "America/Vancouver" });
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
const cta = body.match(/\[Talk to Benji's about [^\]]+ →\]\((\/[^)\s]+)\)/);
check("C6 closing CTA 'Talk to Benji's about X →' links an internal path", cta, cta ? cta[1] : "missing");
const internal = [...new Set([...body.matchAll(/\]\((\/[^)\s#]*)/g)].map((m) => m[1]))];
check("C7 at least one internal link besides the CTA", internal.filter((p) => !cta || p !== cta[1]).length >= 1, internal.join(" "));

// --- Frontmatter / schema inputs ------------------------------------------------------------------
for (const k of ["title", "description", "date", "category", "author", "featuredImage"]) {
  check(`F1 frontmatter has ${k}`, fm[k]);
}
const date = String(fm.date || "");
const modified = String(fm.dateModified || "");
check("F2 date is today or earlier (Vancouver)", date && date <= today, date);
check("F3 dateModified set, >= date, <= today", modified && modified >= date && modified <= today, modified || "missing");
const img = String(fm.featuredImage || "");
check("F4 featuredImage file exists under public/", img && fs.existsSync(path.join(siteDir, "public", img)), img);
const alt = String(fm.featuredImageAlt || "");
check("F5 featuredImageAlt 20-150 chars", alt.length >= 20 && alt.length <= 150, `${alt.length}`);
check("F6 alt text names no brand, client, city or 'our'", alt && !/\b(benji'?s|our|toronto|vancouver)\b/i.test(alt), alt);
const sa = String(fm.shortAnswer || "");
check("F7 shortAnswer is 2-3 sentences, <= 320 chars", sentences(sa) >= 2 && sentences(sa) <= 3 && sa.length <= 320, `${sentences(sa)} sentences, ${sa.length} chars`);
const faq = Array.isArray(fm.faq) ? fm.faq : [];
check("F8 faq has 2-3 items", faq.length >= 2 && faq.length <= 3, `${faq.length}`);
check("F9 every faq question ends in '?' and has an answer", faq.length && faq.every((q) => String(q.question || "").endsWith("?") && String(q.answer || "").trim()), "");
check("F10 no em/en dash in frontmatter text", !/[—–]/.test(JSON.stringify(fm)), "");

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
  const url = `${SITE}/blog/${slug}`;
  const page = await get(`${baseUrl}/blog/${slug}`);
  check("R1 post page returns 200", page.status === 200, `${page.status}`);
  const html = page.text;
  const canon = (html.match(/<link[^>]*rel="canonical"[^>]*href="([^"]*)"/i) || [])[1];
  check("R2 canonical is https://www.benjis.com/blog/<slug>", canon === url, canon || "missing");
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
  check("R15 hero <img> alt equals featuredImageAlt", decode((html.match(/<img[^>]*src="[^"]*\/images\/blog\/[^"]*"[^>]*alt="([^"]*)"/) || html.match(/<img[^>]*alt="([^"]*)"[^>]*src="[^"]*\/images\/blog\//) || [])[1]) === alt);
  check("R16 short answer rendered on the page", sa && html.includes("Short answer"));

  const robots = await get(`${baseUrl}/robots.txt`);
  const groups = robotsGroups(robots.text);
  const blocked = SEARCH_BOTS.filter((bot) => groups.some((g) => g.agents.some((a) => a.toLowerCase() === bot.toLowerCase()) && g.disallow.includes("/")));
  check("R17 robots.txt blocks no search/answer bot or '*' from /", robots.status === 200 && blocked.length === 0, blocked.join(" "));
  check("R18 robots.txt points to the sitemap", /Sitemap:\s*https:\/\/www\.benjis\.com\/sitemap\.xml/i.test(robots.text));
  const llms = await get(`${baseUrl}/llms.txt`);
  check("R19 llms.txt lists the post", llms.status === 200 && llms.text.includes(`/blog/${slug})`));
  const sm = await get(`${baseUrl}/sitemap.xml`);
  const entry = (sm.text.match(new RegExp(`<url>(?:(?!</url>)[\\s\\S])*?/blog/${slug}</loc>[\\s\\S]*?</url>`)) || [])[0] || "";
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
for (const r of results) {
  if (!r.ok) fails++;
  console.log(`${r.ok ? "PASS" : "FAIL"}  ${r.id}${r.detail ? `  [${r.detail}]` : ""}`);
}
console.log(`${fails === 0 ? "ALL PASS" : `${fails} FAIL`} (${results.length} checks${baseUrl ? "" : ", static only: rerun with --base-url for rendered checks"})`);
process.exit(fails ? 1 : 0);
