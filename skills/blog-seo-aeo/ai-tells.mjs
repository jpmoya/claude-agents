// AI-tells rules A1-A10 for check.mjs --ai-tells (#892) and the writer's skills/ai-tells/check.mjs (#895): wording
// patterns typical of AI-written prose, after Wikipedia's "Signs of AI writing" field guide. The one place the rules,
// word lists, phrases and thresholds live. Pure and deterministic: no I/O and no dependencies.
//   prepare(fm, body)  -> { text, headings, rawBody }: the scanned text (title, description, shortAnswer, every faq
//                         question and answer, and the body without fenced code, inline code, tags and link URLs)
//   analyse(input, { extraBannedWords, allowWords }) -> { words, checks: [{ id, label, status, count, snippets }] }
//                         status is "PASS" or "FAIL" (strict, #895)
//   aiTellsOptions(profile) -> { extraBannedWords, allowWords } from the profile's ai_tells (throws on a bad value)
//   formatDetail(check) -> "<count>" or "<count>: \"snippet\" | \"snippet\"" (at most 3 snippets)

export const A1_WORDS = [
  "delve", "delves", "delving", "tapestry", "testament", "pivotal", "realm", "embark", "intricate", "intricacies",
  "vibrant", "bustling", "nestled", "boasts", "showcasing", "showcases", "underscores", "underscoring", "unwavering",
  "seamless", "seamlessly", "robust", "leverage", "leveraging", "elevate", "elevates", "empower", "empowers",
  "empowering", "foster", "fosters", "fostering", "meticulous", "meticulously", "multifaceted", "holistic",
  "synergy", "paramount", "commendable", "invaluable", "unparalleled", "transformative", "revolutionize",
  "game-changer", "game-changing", "cutting-edge", "best-in-class", "ever-evolving", "ever-changing",
  "journey", "unlock", "unlocks", "unleash", "harness", "streamline", "streamlines", "streamlined",
  "effortless", "effortlessly", "crucial", "vital", "enhance", "enhances",
];
export const A2_PHRASES = [
  "it's worth noting", "it is worth noting", "it's important to note", "it is important to note", "in today's",
  "fast-paced", "let's dive", "dive into", "in conclusion", "in summary", "look no further", "the world of",
  "take it to the next level", "to the next level", "plays a crucial role", "plays a vital role", "plays a key role",
  "a wide range of", "a myriad of", "in the realm of", "when it comes to", "stands as", "serves as a",
  "nothing short of", "rest assured", "navigate the", "navigating the", "i hope this helps", "great question",
  "as an ai", "more than just",
];
// A sentence start is the start of a line (a paragraph, a heading, a frontmatter field) or follows . ! or ?
const A3_PATTERNS = [
  /\b(?:isn't|is not|aren't|are not|wasn't|was not|not)\s+(?:just|merely|simply)\b/gi,
  /\bnot only\b[^.!?\n]{1,80}?\bbut(?: also)?\b/gi,
  /\b(?:it's|this is|that's)\s+not\s+[^.!?\n]{1,60}?[.,;:—–]\s*(?:it's|this is|that's)\b/gi,
  /(?:^|[.!?]\s+)At the end of the day,/gm,
  /\bwhether you're\s+[^.!?\n]{1,60}?\s+or\s+/gi,
  /\bnot\s+(?:because|about)\s+[^.!?\n]{1,60}?[,;—–]\s*but\b/gi,
];
const A4 = /,\s+(?:highlighting|underscoring|showcasing|ensuring|reflecting|emphasi[sz]ing|demonstrating|illustrating|making it|allowing (?:you|them|teams))\b/gi;
const A5 = /(?:^|[.!?]\s+)(?:Additionally|Furthermore|Moreover|Ultimately|In addition|Overall|Notably|Importantly|Consequently|Indeed),/gm;
const A6 = /\b[A-Za-z][\w'-]*,\s+[A-Za-z][\w'-]*,?\s+and\s+[A-Za-z][\w'-]*\b/g;
const A7 = /\p{Extended_Pictographic}/gu;
const A9 = /^\s*[-*]\s+\*\*[^*]{1,40}:\*\*/gm;
const A10 = /[—–]/g; // em and en dash; the threshold is check.mjs C5's: at most one
const WORDS = /[A-Za-z][\w'-]*/g;

const LABELS = {
  A1: "A1 no AI-favoured words",
  A2: "A2 no stock AI phrases",
  A3: 'A3 negative parallelism ("not X, it\'s Y")',
  A4: 'A4 trailing "-ing" commentary clauses',
  A5: "A5 transition openers (Additionally, Moreover...)",
  A6: "A6 lists-of-three density",
  A7: "A7 no emoji",
  A8: "A8 no Title Case headings",
  A9: 'A9 "**Label:** text" bullet runs',
  A10: "A10 at most one em/en dash",
};

const normalise = (s) => String(s ?? "").replace(/[’‘]/g, "'").replace(/[“”]/g, '"');
const reEscape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const entryPattern = (entry) => reEscape(normalise(entry).trim()).replace(/-/g, "[- ]");
const stripFences = (s) => s.replace(/^[ \t]*(```|~~~)[\s\S]*?^[ \t]*\1[^\n]*$/gm, " ");

// The text the A-checks read: only these frontmatter fields, then the body without code, tags and link URLs.
export function prepare(fm, body) {
  fm = fm && typeof fm === "object" ? fm : {};
  const faq = Array.isArray(fm.faq) ? fm.faq : [];
  const fields = [fm.title, fm.description, fm.shortAnswer];
  for (const q of faq) fields.push(q?.question, q?.answer);
  const rawBody = String(body ?? "");
  const unfenced = stripFences(rawBody);
  const cleanBody = unfenced
    .replace(/`[^`\n]*`/g, " ")
    .replace(/<[^>\n]+>/g, " ")
    .replace(/!?\[([^\]\n]*)\]\([^)\n]*\)/g, "$1");
  const headings = [...unfenced.matchAll(/^#{1,3}\s+(.+)$/gm)].map((m) => m[1].trim());
  const text = [...fields.filter((f) => f != null && String(f).trim()).map(String), cleanBody].join("\n\n");
  return { text, headings, rawBody };
}

// The match plus up to 3 following words of the same sentence, whitespace collapsed.
function snippet(text, index, match) {
  const rest = text.slice(index + match.length).match(/^[^.!?\n]*/)[0];
  const tail = rest.match(/^\S*(?:\s+\S+){0,3}/)[0];
  return (match + tail).replace(/\s+/g, " ").trim();
}

export function analyse({ text = "", headings = [], rawBody = "" } = {}, { extraBannedWords = [], allowWords = [] } = {}) {
  const t = normalise(text);
  const words = (t.match(WORDS) || []).length;
  const per1k = (n) => (words ? (n * 1000) / words : 0);
  const allowed = new Set(allowWords.map((w) => normalise(w).trim().toLowerCase()));
  const keep = (e) => !allowed.has(normalise(e).trim().toLowerCase());
  const found = (re) => [...t.matchAll(re)].map((m) => {
    const lead = m[0].match(/^(?:[.!?]\s+)?/)[0].length; // sentence-start rules: drop the previous sentence's stop
    return { index: m.index + lead, match: m[0].slice(lead) };
  });
  const snippets = (ms) => ms.map((m) => snippet(t, m.index, m.match));

  // whole word: \b...\b, written as (?<!\w)...(?!\w) so a profile entry ending in a symbol ("c++") still matches
  const a1List = [...A1_WORDS, ...extraBannedWords.map(String)].filter(keep);
  const a1 = a1List.length ? found(new RegExp(`(?<!\\w)(?:${a1List.map(entryPattern).join("|")})(?!\\w)`, "gi")) : [];
  // substring bounded by non-letters
  const a2 = A2_PHRASES.filter(keep)
    .flatMap((p) => found(new RegExp(`(?<![A-Za-z])${entryPattern(p)}(?![A-Za-z])`, "gi")))
    .sort((x, y) => x.index - y.index);
  const a3 = A3_PATTERNS.flatMap((re) => found(re)).sort((x, y) => x.index - y.index);
  const a4 = found(A4);
  const a5 = found(A5);
  const a6 = found(A6);
  const a7 = found(A7);
  const a8 = headings.map(normalise).filter((h) => {
    const ws = h.split(/\s+/).filter((w) => /^[A-Za-z]/.test(w) && w.length > 3);
    return ws.length >= 3 && ws.every((w) => /^[A-Z]/.test(w));
  });
  const a9 = [...normalise(rawBody).matchAll(A9)].map((m) => m[0].trim());
  const a10 = found(A10);

  // strict (#895): two statuses only, each rule FAILs at its lowest trigger point
  const status = (fail) => (fail ? "FAIL" : "PASS");
  const mk = (id, list, st) => ({ id, label: LABELS[id], status: st, count: list.length, snippets: list.slice(0, 3) });
  const checks = [
    mk("A1", snippets(a1), status(a1.length >= 1)),
    mk("A2", snippets(a2), status(a2.length >= 1)),
    mk("A3", snippets(a3), status(a3.length >= 1)),
    mk("A4", snippets(a4), status(a4.length >= 1)),
    mk("A5", snippets(a5), status(a5.length >= 1)),
    mk("A6", snippets(a6), status(per1k(a6.length) > 8)),
    mk("A7", snippets(a7), status(a7.length >= 1)),
    mk("A8", a8, status(a8.length >= 1)),
    mk("A9", a9, status(a9.length >= 4)),
    mk("A10", snippets(a10), status(a10.length >= 2)),
  ];
  return { words, checks };
}

// The profile's optional ai_tells.extra_banned_words / ai_tells.allow_words, validated as profile.py does (a profile
// given as JSON reaches its callers unvalidated). Throws on a wrong type; {} when the profile has no ai_tells.
export function aiTellsOptions(p) {
  if (!p || typeof p !== "object" || !("ai_tells" in p)) return {};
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

export function formatDetail(check) {
  const quoted = check.snippets.slice(0, 3).map((s) => `"${s}"`).join(" | ");
  return quoted ? `${check.count}: ${quoted}` : `${check.count}`;
}
