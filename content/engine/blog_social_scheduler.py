#!/usr/bin/env python3
"""Daily Buffer scheduler for Benji's blog posts (cron 13:00 and 14:00 UTC; gates on 09:xx America/Toronto).

Rules: claude-agents agents/blog-publisher.md Step 5 as changed by JP, 2026-12-01 (fully automated: no human merge).
The weekly Monday run opens the blog PR, waits for green CI, merges it (blog_merge_and_verify.py) and confirms the post
is live. This script then schedules, per channel (Facebook, LinkedIn, Instagram), two posts from the LIVE POST itself:
extract 1 on go-live day + 1, extract 2 on the first Friday strictly after extract 1's date, both at 16:00
Europe/Madrid, sent to Buffer as customScheduled with an explicit UTC dueAt. Nothing else posts to Buffer.

Candidates: merged PRs of Benjis-Plants/benjis-newwebsite whose head branch is blog/<slug>, merged within the last
WINDOW_DAYS days and on or after AUTO_FROM, and that ADDED content/blog/<slug>.mdx (edit, link-fix and backfill PRs
are not new posts and are ignored). Posts merged before AUTO_FROM were handled by hand and are never touched.
Per-channel copy: for each extract, ONE `claude -p` call (no tools, no retry) gets the live article and writes a
Facebook, a LinkedIn and an Instagram text from the same span (extract 1: title, short answer and intro; extract 2:
first FAQ and its section). Each text is validated (real article sentence quoted or closely paraphrased, every number
in the article, no price/ROI/speed/certification/medical-claim wording, per-channel shape); the live URL is appended
by this script, never by the model. A channel whose copy fails (CLI error, bad JSON, validation) falls back to the old
template text for that channel and the reason is logged. The chosen text is stored in the state-file row (key text,
copySource claude|template) BEFORE the Buffer call, so a re-run schedules the same text and never regenerates; only
rows holding a bufferPostId count as scheduled. No drafts file, no review.

Go-live day = PR mergedAt on the Europe/Madrid calendar, and the live URL must return 200 and be listed on /blog. A
dueAt already in the past is reported and skipped (that extract only). Idempotent per slug, channel and extract: an
extract counts as scheduled if Buffer (all of scheduled/sending/sent/needs_approval/draft posts, paged) or
pipeline/state/scheduled-social.json holds a post for this slug (slug or its URL in the text) on that channel with that
extract's dueAt date.

Instagram needs the hero image: https://www.benjis.com/images/blog/<slug>.jpg must return 200 and image/*.

The Buffer token is read from ~/.config/blog-pipeline/buffer.token inside this script only; never printed or logged.

--no-gate: skip the 09:xx Toronto gate (the Monday run calls this right after the post is confirmed live).
--dry-run: nothing is written to Buffer or to any state file (the write call is unreachable); prints what would happen.
  Dry-run only overrides (ignored otherwise): SCHED_NOW="YYYY-MM-DD HH:MM" (Toronto), SCHED_PRS_FILE (JSON list as
  returned by gh pr list, each item optionally with "files": [{"filename", "status"}]), SCHED_POSTS_DIR (dir of
  <slug>.mdx), SCHED_STATE_FILE, SCHED_HTTP_FILE (JSON {url: [status, content-type]}, unlisted URLs count as 404),
  SCHED_BUFFER_FILE (JSON {"channels": [...], "posts": [...]}; skips the token and network).
"""
import json, os, re, shutil, subprocess, sys, tempfile, urllib.request, urllib.error
import yaml
from datetime import datetime, date, timedelta, timezone
from pathlib import Path
from urllib.parse import urlparse
from zoneinfo import ZoneInfo

TORONTO, MADRID, UTC = ZoneInfo("America/Toronto"), ZoneInfo("Europe/Madrid"), ZoneInfo("UTC")
HOME = Path.home()
REPO = "Benjis-Plants/benjis-newwebsite"
SITE = "https://www.benjis.com"
WINDOW_DAYS = 14
AUTO_FROM = datetime(2026, 12, 1, tzinfo=timezone.utc)  # posts merged before this had their social handled by hand
SITE_CLONE = HOME / "dev/benjis-newwebsite"
LIMITS = {"facebook": 5000, "linkedin": 3000, "instagram": 2200}
CHANNELS_WANTED = ("facebook", "linkedin", "instagram")
CLAUDE_TIMEOUT = 240
ENGINE = HOME / "dev/benjis-content-engine/pipeline/state"
LOG = HOME / "logs/blog-autopublish/social-scheduler.log"
TOKEN_FILE = HOME / ".config/blog-pipeline/buffer.token"
API = "https://api.buffer.com/graphql"
DRY = "--dry-run" in sys.argv
NOGATE = "--no-gate" in sys.argv
_token = None

CREATE_POST = """mutation CreatePost($input: CreatePostInput!) {
  createPost(input: $input) {
    __typename
    ... on PostActionSuccess { post { id status dueAt channelService } }
    ... on InvalidInputError { message }
    ... on UnexpectedError { message }
    ... on LimitReachedError { message }
    ... on UnauthorizedError { message }
    ... on NotFoundError { message }
    ... on RestProxyError { message }
  }
}"""
CHANNELS_Q = "query($o: OrganizationId!) { channels(input: {organizationId: $o}) { id service name isDisconnected isLocked } }"
POSTS_Q = """query($o: OrganizationId!, $after: String) {
  posts(first: 50, after: $after, input: {organizationId: $o, filter: {status: [scheduled, sending, sent, needs_approval, draft]}}) {
    edges { node { id status dueAt channelService text } }
    pageInfo { hasNextPage endCursor }
  }
}"""


def scrub(s):
    s = str(s)
    return s.replace(_token, "<token>") if _token else s


def log(msg):
    line = f"{datetime.now(timezone.utc).strftime('%FT%TZ')} {'[dry-run] ' if DRY else ''}{scrub(msg)}"
    if DRY:
        print(line)
        return
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as f:
        f.write(line + "\n")


def dry_env(name):
    return os.environ.get(name) if DRY else None


def gql(query, variables=None):
    req = urllib.request.Request(API, json.dumps({"query": query, "variables": variables or {}}).encode(),
        {"Authorization": f"Bearer {_token}", "Content-Type": "application/json", "User-Agent": "benjis-content-engine"})
    return json.load(urllib.request.urlopen(req, timeout=30))


def create_post(inp):
    """The only Buffer write. Unreachable in dry-run."""
    if DRY:
        raise RuntimeError("create_post called in dry-run")
    return gql(CREATE_POST, {"input": inp})


def http_probe(url):
    """(status, content_type, final_path). Redirects are followed so a redirected URL is detected by its path."""
    fx = dry_env("SCHED_HTTP_FILE")
    if fx:
        st, ct = json.loads(Path(fx).read_text()).get(url, [404, ""])
        return st, ct, urlparse(url).path
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "benjis-content-engine"})
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.headers.get("Content-Type", ""), urlparse(r.geturl()).path
    except urllib.error.HTTPError as e:
        return e.code, "", urlparse(url).path
    except Exception:
        return 0, "", ""


def slot_date(golive_madrid, extract):
    """Extract 1: go-live day + 1. Extract 2: the first Friday strictly after extract 1's date."""
    d1 = golive_madrid + timedelta(days=1)
    return d1 if extract == 1 else d1 + timedelta(days=((4 - d1.weekday()) % 7) or 7)


def due_at(d):
    return datetime(d.year, d.month, d.day, 16, tzinfo=MADRID).astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def merged_blog_prs():
    fx = dry_env("SCHED_PRS_FILE")
    if fx:
        return json.loads(Path(fx).read_text())
    out = subprocess.run(["gh", "pr", "list", "--repo", REPO, "--state", "merged", "--limit", "60",
                          "--json", "number,headRefName,mergedAt"], capture_output=True, text=True, timeout=90, check=True).stdout
    return json.loads(out)


def pr_added_post(pr, slug):
    """True if the PR ADDED content/blog/<slug>.mdx (a new post, not an edit)."""
    files = pr.get("files")
    if files is None:
        out = subprocess.run(["gh", "api", "--paginate", f"repos/{REPO}/pulls/{pr['number']}/files", "--jq",
                              ".[] | [.status, .filename] | @tsv"], capture_output=True, text=True, timeout=90, check=True).stdout
        files = [{"status": l.split("\t")[0], "filename": l.split("\t")[1]} for l in out.splitlines() if "\t" in l]
    return any(f.get("filename") == f"content/blog/{slug}.mdx" and f.get("status") == "added" for f in files)


def tidy(t):
    """House style: no em or en dashes in social copy."""
    t = re.sub(r"\s*\u2014\s*", ", ", t)
    t = re.sub(r"(\d)\s*\u2013\s*(\d)", r"\1 to \2", t)
    return t.replace("\u2013", "-").strip()


def first_sentences(text, limit):
    text = " ".join(str(text).split())
    out = ""
    for sent in re.split(r"(?<=[.!?])\s+", text):
        if out and len(out) + 1 + len(sent) > limit:
            break
        out = f"{out} {sent}".strip()
    return out if len(out) <= limit else out[:limit].rsplit(" ", 1)[0].rstrip(",;:") + "."


def read_post_raw(slug):
    """(frontmatter dict, body str) of content/blog/<slug>.mdx on origin/main (SCHED_POSTS_DIR in dry-run)."""
    fx = dry_env("SCHED_POSTS_DIR")
    if fx:
        raw = (Path(fx) / f"{slug}.mdx").read_text()
    else:
        raw = subprocess.run(["git", "-C", str(SITE_CLONE), "show", f"origin/main:content/blog/{slug}.mdx"],
                             capture_output=True, text=True, timeout=60, check=True).stdout
    m = re.match(r"---\n(.*?)\n---\n(.*)", raw, re.S)
    return (yaml.safe_load(m.group(1)) or {}, m.group(2)) if m else ({}, raw)


def read_post(slug):
    return read_post_raw(slug)[0]


def extracts_from_post(slug):
    """{1: text, 2: text} built from the live post, or None. Every text carries the live URL."""
    fm = read_post(slug)
    url = f"{SITE}/blog/{slug}"
    title, short = str(fm.get("title") or "").strip(), str(fm.get("shortAnswer") or fm.get("description") or "").strip()
    faq = [q for q in (fm.get("faq") or []) if isinstance(q, dict) and q.get("question") and q.get("answer")]
    if not title or not short:
        return None
    e1 = f"{title}\n\n{first_sentences(short, 600)}\n\nRead the full post: {url}"
    if faq:
        e2 = f"{str(faq[0]['question']).strip()}\n\n{first_sentences(faq[0]['answer'], 600)}\n\nThe full answer: {url}"
    else:
        e2 = f"{first_sentences(fm.get('description') or short, 400)}\n\nThe full post: {url}"
    return {1: tidy(e1), 2: tidy(e2)}


RULES = """You write social media copy for Benji's Plants (office plant service, Toronto) from ONE live blog article.
Write three texts from the SPAN below, one per channel:
- facebook: conversational, 1 to 3 short sentences in total, with exactly ONE question mark in the whole text (the other sentences are statements).
- linkedin: professional, a short point plus a takeaway, 2 to 4 sentences, at most 3 hashtags (zero is fine).
- instagram: short caption, 2 to 4 sentences, no hashtags, never say or imply a clickable link (no "link in bio", "tap", "click").
Hard rules for every text:
- Each text must contain at least one sentence copied word for word (or lightly shortened) from the SPAN, so a reader can find it in the article. Use only facts that appear in the article.
- No new facts, no prices or costs, no speed or ROI promises, no guarantees, no certification claims, no medical claims, no client names.
- Use only material from the SPAN. Every sentence must restate something the article says; no service pitch, no call to book or contact, no advice the article does not give.
- Do not include any URL or link; it is added separately. No em dashes or en dashes. No emojis.
Reply with ONLY a JSON object, no code fence and no commentary: {"facebook": "...", "linkedin": "...", "instagram": "..."}"""
BAD = re.compile(r"\$|\bprices?\b|\bcosts?\b|\bcheap|\baffordabl|\broi\b|return on investment|\bguarantee|\bfaster\b|\bquickly\b|\binstantly\b"
                 r"|\bcertif|\bcures?\b|\bprevents?\b|\btreats?\b|\bheals?\b|boosts? (your |the )?(immun|health|mood)|\bdiagnos",
                 re.I)
IG_BAD = re.compile(r"link in (my |our )?bio|\b(click|tap)\b|\bswipe up\b|clickable", re.I)


def sentences(t):
    return [x for x in re.split(r"(?<=[.!?])\s+|\n+", str(t)) if len(x.split()) >= 4]


def words(t):
    return set(re.findall(r"[a-z0-9']+", t.lower()))


def best_overlap(text, article):
    """Best share of an output sentence's words found in a single article sentence (1.0 = a verbatim quote)."""
    arts = [words(a) for a in sentences(article)]
    best = 0.0
    for sent in sentences(text):
        w = words(sent)
        if w and arts:
            best = max(best, max(len(w & a) / len(w) for a in arts))
    return best


def strip_mdx(body):
    body = re.sub(r"^(import|export) .*$", "", body, flags=re.M)
    body = re.sub(r"<[^>]+>", " ", body)
    body = re.sub(r"[*_`]|^#+\s*", "", body, flags=re.M)
    body = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", body)
    return body.strip()


def spans_for(fm, body):
    """(span1, span2) article text per extract: 1 = title, short answer and intro; 2 = first FAQ and its section."""
    clean = strip_mdx(body)
    intro = clean.split("\n\n", 1)[0]
    short = str(fm.get("shortAnswer") or fm.get("description") or "").strip()
    span1 = f"{str(fm.get('title') or '').strip()}\n{short}\n{intro}"
    faq = [q for q in (fm.get("faq") or []) if isinstance(q, dict) and q.get("question") and q.get("answer")]
    if not faq:
        return span1, f"{fm.get('description') or short}\n{clean[:1500]}"
    q = faq[0]
    key = words(str(q["question"]))
    sect = ""
    paras = [p for p in clean.split("\n\n") if p.strip()]
    scored = sorted(((len(words(p) & key), i) for i, p in enumerate(paras)), reverse=True)
    if scored and scored[0][0] >= 3:
        i = scored[0][1]
        sect = "\n".join(paras[i:i + 3])
    return span1, f"{q['question']}\n{q['answer']}\n{sect}"


def run_claude(prompt, article):
    """One `claude -p` call, no tools, no retry. Returns the model's text or raises. Nested-session env stripped."""
    exe = shutil.which("claude", path=f"{HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin") or "claude"
    env = {k: v for k, v in os.environ.items() if k not in ("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT") and not k.startswith("CLAUDE_CODE_")}
    r = subprocess.run([exe, "-p", prompt, "--tools", "", "--no-session-persistence", "--output-format", "json"],
                       input=article, capture_output=True, text=True, timeout=CLAUDE_TIMEOUT, env=env, cwd=tempfile.gettempdir())
    if r.returncode != 0:
        raise RuntimeError(f"claude exit {r.returncode}: {scrub(r.stderr.strip()[:200])}")
    out = json.loads(r.stdout)
    if out.get("is_error"):
        raise RuntimeError(f"claude error: {scrub(str(out.get('result'))[:200])}")
    return str(out.get("result") or "")


def check_copy(ch, text, article, span):
    """Return (clean text without URL, None) or (None, reason)."""
    t = tidy(re.sub(r"https?://\S+|www\.\S+", "", str(text))).strip()
    t = re.sub(r"[ \t]+\n", "\n", t)
    if not t:
        return None, "empty"
    if BAD.search(t):
        return None, f"banned wording {BAD.search(t).group(0)!r}"
    if ch == "instagram" and IG_BAD.search(t):
        return None, "clickable-link claim"
    nums = set(re.findall(r"\d+(?:[.,]\d+)?", t))
    missing = sorted(n for n in nums if n not in article)
    if missing:
        return None, f"numbers not in the article {missing}"
    tags = re.findall(r"(?<!\w)#\w+", t)
    if ch == "linkedin" and len(tags) > 3:
        return None, f"{len(tags)} hashtags"
    if ch != "linkedin" and tags:
        return None, "hashtags not wanted"
    n = len(sentences(re.sub(r"(?<!\w)#\w+", "", t)))
    if ch == "facebook" and (t.count("?") != 1 or not 1 <= n <= 3):
        return None, f"facebook needs 1 question and 1-3 sentences (got {t.count('?')} ?, {n} sentences)"
    if ch == "instagram" and not 2 <= n <= 4:
        return None, f"instagram needs 2-4 sentences (got {n})"
    if ch == "linkedin" and not 2 <= n <= 5:
        return None, f"linkedin needs a point plus a takeaway (got {n} sentences)"
    ov = best_overlap(t, span)
    if ov < 0.6:
        return None, f"no article sentence quoted or closely paraphrased (best overlap {ov:.2f})"
    return t, None


def generate_copy(slug, ex, span, article, url, fallback):
    """{channel: (text, source)} for one extract. One CLI call; any failure falls back per channel, logged."""
    got = {}
    try:
        raw = run_claude(f"{RULES}\n\nSPAN (write from this; it is part of the article that follows):\n{span}\n\nThe full article is on stdin.", article)
        raw = re.sub(r"^```(?:json)?\s*|\s*```$", "", raw.strip())
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError("not a JSON object")
    except Exception as e:
        log(f"{slug}: extract {ex} copy generation failed ({type(e).__name__}: {scrub(e)}), template used for all channels")
        data = {}
    for ch in CHANNELS_WANTED:
        t, why = check_copy(ch, data.get(ch), article, span) if data else (None, None)
        if t:
            # Instagram: the article link on its own line; the others end with it as well.
            got[ch] = (f"{t}\n\n{url}", "claude")
        else:
            if data:
                log(f"{slug}: {ch} extract {ex} generated copy rejected ({why}), template used")
            got[ch] = (fallback, "template")
    return got


def buffer_snapshot():
    """(channels {service: {id, ok, name}}, posts [node]) from Buffer, read-only. Fixture in dry-run if given."""
    global _token
    fx = dry_env("SCHED_BUFFER_FILE")
    if fx:
        raw = json.loads(Path(fx).read_text())
        rows, posts = raw["channels"], raw["posts"]
    else:
        _token = TOKEN_FILE.read_text().strip()
        org = gql("{ account { organizations { id } } }")["data"]["account"]["organizations"][0]["id"]
        rows = gql(CHANNELS_Q, {"o": org})["data"]["channels"]
        posts, after = [], None
        while True:
            r = gql(POSTS_Q, {"o": org, "after": after})
            if r.get("errors"):
                raise RuntimeError(f"posts query failed: {scrub(r['errors'])}")
            p = r["data"]["posts"]
            posts += [e["node"] for e in p["edges"]]
            if not p["pageInfo"]["hasNextPage"]:
                break
            after = p["pageInfo"]["endCursor"]
    chans = {}
    for r in rows:  # first usable channel per service wins
        svc = r["service"].lower()
        ok = not (r.get("isDisconnected") or r.get("isLocked"))
        if svc not in chans or (ok and not chans[svc]["ok"]):
            chans[svc] = {"id": r["id"], "ok": ok, "name": r.get("name")}
    return chans, posts, (org if not fx else None)


def save_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".sched-", suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, path)


def main():
    now_utc = datetime.now(UTC)
    now_tor = now_utc.astimezone(TORONTO)
    if dry_env("SCHED_NOW"):
        now_tor = datetime.strptime(os.environ["SCHED_NOW"], "%Y-%m-%d %H:%M").replace(tzinfo=TORONTO)
        now_utc = now_tor.astimezone(UTC)
    if not NOGATE and now_tor.strftime("%H") != "09":
        log(f"gate closed: Toronto hour is {now_tor.strftime('%H')}, not 09")
        return 0

    state_path = Path(dry_env("SCHED_STATE_FILE") or ENGINE / "scheduled-social.json")
    if state_path.exists():
        state = json.loads(state_path.read_text())
    else:
        state = []
        if not DRY:
            save_json(state_path, state)
    # candidates: merged blog/<slug> PRs that added a new post
    if not DRY:
        subprocess.run(["timeout", "90", "git", "-C", str(SITE_CLONE), "fetch", "-q", "origin", "main"], check=False)
    cands = []
    for pr in merged_blog_prs():
        br = pr.get("headRefName", "")
        if not br.startswith("blog/") or not pr.get("mergedAt"):
            continue
        slug = br[len("blog/"):]
        merged = datetime.fromisoformat(pr["mergedAt"].replace("Z", "+00:00"))
        if merged < AUTO_FROM or now_utc - merged > timedelta(days=WINDOW_DAYS):
            continue
        if not pr_added_post(pr, slug):
            continue
        cands.append((slug, pr["number"], merged))
    log(f"run {now_tor.date()}: {len(cands)} merged new-post PR(s) in the last {WINDOW_DAYS} days")
    if not cands:
        return 0

    chans, posts, org = None, None, None
    rc = 0
    for slug, num, merged in cands:
        url = f"{SITE}/blog/{slug}"
        st, _, path = http_probe(url)
        if st != 200 or path.rstrip("/") != f"/blog/{slug}":
            log(f"{slug}: not live yet (HTTP {st}), nothing scheduled")
            continue
        if not on_listing(slug):
            log(f"{slug}: live but not on /blog yet, nothing scheduled")
            continue
        golive = merged.astimezone(MADRID).date()
        try:
            texts = extracts_from_post(slug)
        except Exception as e_:
            texts = None
            log(f"{slug}: cannot read the post file ({type(e_).__name__}: {scrub(e_)})")
        if not texts:
            log(f"{slug}: no usable title/shortAnswer in the post, nothing scheduled")
            rc = 1
            continue
        todo = []
        for ch, ex in [(c, e) for e in (1, 2) for c in CHANNELS_WANTED]:
            dd = slot_date(golive, ex)
            when = due_at(dd)
            if datetime.strptime(when, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC) <= now_utc:
                log(f"{slug}: {ch} extract {ex} dueAt {when} is already past, skipped")
                continue
            if any(s.get("slug") == slug and s.get("channel") == ch and str(s.get("dueAt", ""))[:10] == when[:10]
                   and s.get("bufferPostId") for s in state):
                log(f"{slug}: {ch} extract {ex} {when} already in scheduled-social.json, skipped")
                continue
            todo.append((ch, ex, when))
        if not todo:
            continue
        if chans is None:
            try:
                chans, posts, org = buffer_snapshot()
            except Exception as ex_:
                log(f"BUFFER BLOCKED: cannot read channels/posts ({type(ex_).__name__}: {scrub(ex_)})")
                return 1
        ig_ok = None
        gens, article, spans = {}, None, None
        for ch, ex, when in todo:
            if any(p.get("channelService", "").lower() == ch and (slug in p.get("text", "") or url in p.get("text", ""))
                   and str(p.get("dueAt") or "")[:10] == when[:10] for p in posts):
                log(f"{slug}: {ch} extract {ex} {when} already in Buffer, skipped")
                continue
            c = chans.get(ch)
            if not c:
                log(f"{slug}: no {ch} channel in Buffer, skipped"); rc = 1; continue
            if not c["ok"]:
                log(f"{slug}: {ch} channel ({c['name']}) is disconnected or locked, skipped"); rc = 1; continue
            inp = {"channelId": c["id"], "text": None, "schedulingType": "automatic", "mode": "customScheduled",
                   "dueAt": when, "needsApproval": False, "assets": [], "source": "blog-publisher"}
            if ch == "facebook":
                inp["metadata"] = {"facebook": {"type": "post"}}
            elif ch == "instagram":
                img = f"{SITE}/images/blog/{slug}.jpg"
                if ig_ok is None:
                    s2, ct, _ = http_probe(img)
                    ig_ok = s2 == 200 and ct.lower().startswith("image/")
                    if not ig_ok:
                        log(f"{slug}: Instagram hero {img} is HTTP {s2} {ct!r}, Instagram skipped")
                if not ig_ok:
                    rc = 1
                    continue
                inp["assets"] = [{"image": {"url": img}}]
                inp["metadata"] = {"instagram": {"type": "post", "shouldShareToFeed": True}}
            row = next((s for s in state if s.get("slug") == slug and s.get("channel") == ch
                        and str(s.get("dueAt", ""))[:10] == when[:10] and not s.get("bufferPostId")), None)
            if row and row.get("text"):
                text, src = row["text"], row.get("copySource", "stored")
                log(f"{slug}: {ch} extract {ex} reusing the stored copy ({src}), not regenerating")
            else:
                if ex not in gens:
                    try:
                        if article is None:
                            fm_, body_ = read_post_raw(slug)
                            spans = spans_for(fm_, body_)
                            faq_txt = "\n".join(f"{q.get('question')}\n{q.get('answer')}" for q in (fm_.get("faq") or []) if isinstance(q, dict))
                            article = f"{fm_.get('title')}\n{fm_.get('shortAnswer') or fm_.get('description') or ''}\n{strip_mdx(body_)}\n{faq_txt}"
                        gens[ex] = generate_copy(slug, ex, spans[ex - 1], article, url, texts[ex])
                    except Exception as e_:
                        log(f"{slug}: extract {ex} copy setup failed ({type(e_).__name__}: {scrub(e_)}), template used")
                        gens[ex] = {c_: (texts[ex], "template") for c_ in CHANNELS_WANTED}
                text, src = gens[ex][ch]
            if len(text) > LIMITS[ch]:
                log(f"{slug}: {ch} extract {ex} text is {len(text)} chars (limit {LIMITS[ch]}), skipped")
                rc = 1
                continue
            inp["text"] = text
            if DRY:
                log(f"WOULD SCHEDULE {slug} {ch} (channel {c['name']}) extract {ex} mode customScheduled dueAt {when} copy {src}:\n{text}\n---")
                continue
            if not row:
                row = {"slug": slug, "channel": ch, "extract": ex, "dueAt": when, "text": text, "copySource": src, "bufferPostId": None}
                state.append(row)
                save_json(state_path, state)  # the copy is fixed before the Buffer call; no bufferPostId = not scheduled yet
            try:
                r = create_post(inp)
                res = (r.get("data") or {}).get("createPost") or {}
                if r.get("errors") or res.get("__typename") != "PostActionSuccess":
                    raise RuntimeError(f"{res.get('__typename', 'error')}: {res.get('message') or r.get('errors')}")
                row["bufferPostId"] = res["post"]["id"]
                save_json(state_path, state)  # persist after every post so a crash cannot cause a duplicate
                posts.append({"channelService": ch, "text": text, "dueAt": when})
                log(f"SCHEDULED {slug} {ch} extract {ex} dueAt {when} post {res['post']['id']}")
            except Exception as e:
                rc = 1
                log(f"FAILED {slug} {ch} extract {ex}: {type(e).__name__}: {scrub(e)}")
    return rc


def on_listing(slug):
    if dry_env("SCHED_HTTP_FILE"):
        return http_probe(f"{SITE}/blog")[0] == 200
    try:
        req = urllib.request.Request(f"{SITE}/blog", headers={"User-Agent": "benjis-content-engine"})
        with urllib.request.urlopen(req, timeout=30) as r:
            return f"/blog/{slug}" in r.read().decode("utf-8", "replace")
    except Exception:
        return False


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as ex:
        log(f"ERROR {type(ex).__name__}: {ex}")
        sys.exit(1)
