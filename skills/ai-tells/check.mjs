#!/usr/bin/env node
// AI-tells runner for one draft, text file or page (#895): the A1-A10 wording checks of
// ../blog-seo-aeo/ai-tells.mjs (the one rule source; this file holds no rule, word or phrase). Read-only.
// Usage: node check.mjs <file|url> [--brand <b> | --profile-json <file>]
//   .mdx / .md   the --- YAML frontmatter (parsed by python3 + PyYAML, as content/engine/profile.py needs) and the
//                body, scanned exactly as blog-seo-aeo/check.mjs --ai-tells scans a post
//   http(s) URL  fetched (redirects followed, 15 s timeout); <main> (else <body>) without script, style, noscript,
//                svg and template; h1-h3 are the headings; <li><strong>Label:</strong> ...</li> counts as a
//                "- **Label:** ..." bullet
//   other files  plain text: the whole file, with #/##/### lines as headings
//   --brand loads the profile through content/engine/profile.py; --profile-json reads one; with neither, no
//   ai_tells overrides apply. Only the profile's ai_tells.extra_banned_words / ai_tells.allow_words are used.
// Output: one "PASS|FAIL  <label>  [<detail>]" line per check, then "ALL PASS (10 checks)" or "<n> FAIL (10 checks)".
// Exit 0 = no FAIL, 1 = at least one FAIL, 2 = usage or tooling error. A tooling error (unreadable file, YAML error,
// fetch error or non-2xx, bad profile or ai_tells value) is also reported through content/engine/report_error.py
// (route ai-tells/check.mjs; the message carries the error text, the input kind and a URL's host only).
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { analyse, prepare, formatDetail, aiTellsOptions } from "../blog-seo-aeo/ai-tells.mjs";

const USAGE = "usage: node check.mjs <file|url> [--brand <b> | --profile-json <file>]";
const ROUTE = "ai-tells/check.mjs";
const ENGINE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../content/engine");
const FETCH_TIMEOUT_MS = 15000;

function usage(message) {
  if (message) console.error(message);
  console.error(USAGE);
  process.exit(2);
}

// --- arguments ------------------------------------------------------------------------------------------------------
const args = process.argv.slice(2);
const flags = {};
const inputs = [];
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === "--brand" || a === "--profile-json") {
    const v = args[++i];
    if (v === undefined || v.startsWith("--")) usage(`${a} needs a value`);
    flags[a] = v;
  } else if (a.startsWith("--")) usage(`unknown option ${a}`);
  else inputs.push(a);
}
if (inputs.length !== 1) usage(inputs.length ? "give one file or URL" : "");
if (flags["--brand"] && flags["--profile-json"]) usage("use --brand or --profile-json, not both");
const input = inputs[0];
const isUrl = /^https?:\/\//i.test(input);
const kind = isUrl ? "url" : /\.mdx?$/i.test(input) ? "mdx" : "txt";
let brand = flags["--brand"] || "unknown";
// what stderr and the report may show of a URL: its host only (never user:password, path or query string)
let urlHost = "";
if (isUrl) {
  try {
    urlHost = new URL(input).host;
  } catch {
    urlHost = "invalid URL";
  }
}
const noUrls = (s) => String(s).replace(/https?:\/\/\S+/gi, "<url>");

// A tooling error: stderr gets the full text; the report gets only the error text, the input kind and a URL's host.
function toolError(stderrText, reportText) {
  console.error(stderrText);
  const where = `input ${kind}${isUrl ? `, host ${urlHost}` : ""}`;
  const message = `ai-tells runner: ${reportText} (${where})`;
  spawnSync("python3", ["-I", path.join(ENGINE, "report_error.py"), "--route", ROUTE, "--brand", brand, "--message", message],
    { encoding: "utf8", stdio: ["ignore", "ignore", "inherit"] });
  process.exit(2);
}

// --- profile (only ai_tells is read) ---------------------------------------------------------------------------------
let profile = {};
if (flags["--profile-json"]) {
  try {
    profile = JSON.parse(fs.readFileSync(flags["--profile-json"], "utf8"));
  } catch (e) {
    toolError(`cannot load the profile JSON ${flags["--profile-json"]}: ${e.message}`,
      `cannot load the profile JSON (${e.code || e.name})`);
  }
} else if (flags["--brand"]) {
  // profile.py reports its own failures (route profile.py), so this exit 2 is not reported again
  const r = spawnSync("python3", ["-I", path.join(ENGINE, "profile.py"), flags["--brand"]], { encoding: "utf8" });
  if (r.status !== 0) {
    console.error(`cannot load the brand profile: ${(r.stderr || r.error?.message || "").trim()}`);
    process.exit(2);
  }
  try {
    profile = JSON.parse(r.stdout);
  } catch (e) {
    toolError(`cannot read the brand profile from profile.py: ${e.message}`, `cannot read the brand profile (${e.name})`);
  }
}
if (profile && typeof profile === "object" && typeof profile.brand === "string" && profile.brand) brand = profile.brand;
let options;
try {
  options = aiTellsOptions(profile);
} catch (e) {
  toolError(e.message, e.message);
}

// --- input -> { text, headings, rawBody } ----------------------------------------------------------------------------
// The frontmatter block as gray-matter (blog-seo-aeo/check.mjs) splits it: the file starts with ---, the block ends at
// the next line starting ---, and the body starts after that line.
function splitFrontmatter(raw) {
  if (!raw.startsWith("---") || raw[3] === "-") return { yamlText: null, body: raw };
  const rest = raw.slice(3);
  const close = rest.indexOf("\n---");
  if (close === -1) return { yamlText: rest, body: "" };
  let body = rest.slice(close + 4);
  if (body[0] === "\r") body = body.slice(1);
  if (body[0] === "\n") body = body.slice(1);
  return { yamlText: rest.slice(0, close), body };
}

const YAML_TO_JSON = `import json, sys
try:
    import yaml
    d = yaml.safe_load(sys.stdin.read())
    # allow_nan=False: a .nan / .inf value is not JSON, so it is a YAML error here, not a crash in JSON.parse
    sys.stdout.write(json.dumps(d if d is not None else {}, default=str, allow_nan=False))
except Exception as e:
    # a YAML error: the problem and its position only (str(e) also quotes the offending lines of the draft)
    mark, problem = getattr(e, "problem_mark", None), getattr(e, "problem", None)
    text = f"{problem} at line {mark.line + 1}, column {mark.column + 1}" if mark and problem else str(e)
    sys.stderr.write(" ".join(f"{type(e).__name__}: {text}".split()))
    sys.exit(3)
`;

function parseYaml(yamlText) {
  const r = spawnSync("python3", ["-I", "-c", YAML_TO_JSON], { input: yamlText, encoding: "utf8" });
  if (r.status !== 0) {
    const why = (r.stderr || r.error?.message || `python3 exit ${r.status}`).trim();
    toolError(`invalid frontmatter YAML in ${input}: ${why}`, `invalid frontmatter YAML: ${why}`);
  }
  try {
    return JSON.parse(r.stdout);
  } catch (e) {
    return toolError(`invalid frontmatter in ${input}: ${e.message}`, `invalid frontmatter: ${e.name}`);
  }
}

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', nbsp: " ", rsquo: "’", lsquo: "‘", ldquo: "“", rdquo: "”", mdash: "—", ndash: "–" };
const decodeEntities = (s) =>
  s.replace(/&(#[xX][0-9a-fA-F]+|#\d+|[A-Za-z]+);/g, (m, e) => {
    if (e[0] !== "#") return ENTITIES[e.toLowerCase()] ?? m;
    const n = e[1] === "x" || e[1] === "X" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
    try {
      return String.fromCodePoint(n);
    } catch {
      return m;
    }
  });
const BLOCK_TAG = /<\/?(?:address|article|aside|blockquote|br|dd|div|dl|dt|figcaption|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|table|tbody|td|tfoot|th|thead|tr|ul)\b[^>]*>/gi;
const inlineText = (s) => decodeEntities(s.replace(/<[^>]*>/g, " ")).replace(/\s+/g, " ").trim();

function htmlInput(html) {
  let doc = html.replace(/<!--[\s\S]*?-->/g, " ");
  const part = doc.match(/<main\b[^>]*>([\s\S]*?)<\/main\s*>/i) || doc.match(/<body\b[^>]*>([\s\S]*?)<\/body\s*>/i);
  if (part) doc = part[1];
  doc = doc.replace(/<(script|style|noscript|svg|template)\b[^>]*>[\s\S]*?<\/\1\s*>/gi, " ");
  const headings = [...doc.matchAll(/<h([1-3])\b[^>]*>([\s\S]*?)<\/h\1\s*>/gi)].map((m) => inlineText(m[2])).filter(Boolean);
  // <li><strong>Label:</strong> rest</li> -> "- **Label:** rest", so A9 reads HTML bullets as it reads markdown ones
  doc = doc.replace(/<li\b[^>]*>\s*<(strong|b)\b[^>]*>([\s\S]*?)<\/\1\s*>([\s\S]*?)<\/li\s*>/gi, (m, _tag, label, rest) => {
    const l = inlineText(label);
    return l.endsWith(":") ? `\n- **${l}** ${inlineText(rest)}\n` : m;
  });
  const text = decodeEntities(doc.replace(BLOCK_TAG, "\n").replace(/<[^>]*>/g, " "))
    .split("\n")
    .map((l) => l.replace(/\s+/g, " ").trim())
    .filter(Boolean)
    .join("\n");
  return { text, headings, rawBody: text };
}

async function readInput() {
  if (isUrl) {
    let res;
    let html;
    try {
      res = await fetch(input, { redirect: "follow", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
      html = await res.text();
    } catch (e) {
      const why = noUrls(e?.cause?.code || e?.cause?.message || e?.message || e?.name || "error");
      toolError(`cannot fetch ${urlHost}: ${why}`, `fetch failed (${why})`);
    }
    if (!res.ok) toolError(`cannot fetch ${urlHost}: HTTP ${res.status}`, `fetch failed: HTTP ${res.status}`);
    return htmlInput(html);
  }
  let raw;
  try {
    raw = fs.readFileSync(input, "utf8");
  } catch (e) {
    toolError(`cannot read ${input}: ${e.code || e.message}\n${USAGE}`, `cannot read the input file (${e.code || e.name})`);
  }
  if (kind === "mdx") {
    const { yamlText, body } = splitFrontmatter(raw);
    return prepare(yamlText === null ? {} : parseYaml(yamlText), body);
  }
  const headings = [...raw.matchAll(/^#{1,3}\s+(.+)$/gm)].map((m) => m[1].trim());
  return { text: raw, headings, rawBody: raw };
}

// --- run -------------------------------------------------------------------------------------------------------------
const { checks } = analyse(await readInput(), options);
let fails = 0;
for (const c of checks) {
  if (c.status === "FAIL") fails++;
  console.log(`${c.status}  ${c.label}  [${formatDetail(c)}]`);
}
console.log(`${fails ? `${fails} FAIL` : "ALL PASS"} (${checks.length} checks)`);
process.exit(fails ? 1 : 0);
