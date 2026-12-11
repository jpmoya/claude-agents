#!/usr/bin/env python3
"""Fortnightly industry intel for one brand profile: scrape new industry pages and record public engagement.

Run:  python3 -I content/engine/industry_intel.py --brand <brand> [--dry-run] [--force] [--today YYYY-MM-DD]
  --dry-run  fetch and parse, write nothing, print the summary (robots decisions, counts per source)
  --force    run even when the fortnight gate says not due (manual run); robots and rate limits still apply
Cron (VM, UTC clock): 30 15 * * 1, every Monday. The day counter in industry-sources.yml (anchor + every_days)
decides which Mondays really run, so the job runs every 14 days and never on the off weeks.

Store (private analysis only, never published), under the store_dir of the brand's industry-sources.yml:
  items.jsonl       one row per stored page (deduped by canonical URL hash)
  engagement.jsonl  one row per video per run (public view counts only)
  digest-<date>.md  readable summary of the run
  state.json        last_run date, used by the gate
Brands without an industry-sources.yml are skipped. Exit 0 ok or not due, 2 bad config, 1 every source failed.
"""
import argparse, datetime as dt, hashlib, json, re, sys, time
import urllib.error, urllib.parse, urllib.request, urllib.robotparser
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path

import yaml

ENGINE = Path(__file__).resolve().parent
BRANDS = ENGINE.parent / "brands"
KINDS = {"competitor", "supplier", "thought_leader", "standards"}
SOCIAL_STATUSES = {"blocked", "needs_api_key"}
BLOG_SEGS = {"blog", "blogs", "blogposts", "news", "articles", "insights", "posts", "resources"}
SKIP_RE = re.compile(r"/(category|tag|tags|author|page|search|feed|wp-content|cart|shop|product|products)(/|$)", re.I)
SKIP_TAGS = {"script", "style", "noscript", "svg", "nav", "footer", "header", "form", "aside", "button", "iframe"}
BLOCK_TAGS = {"p", "h1", "h2", "h3", "h4", "li", "br", "div", "tr"}
YT_API = "https://www.googleapis.com/youtube/v3"


class ConfigError(Exception):
    pass


def load_sources(path):
    try:
        cfg = yaml.safe_load(Path(path).read_text())
    except (OSError, yaml.YAMLError) as e:
        raise ConfigError(f"cannot read {path}: {e}")
    if not isinstance(cfg, dict) or not isinstance(cfg.get("sources"), list):
        raise ConfigError(f"{path}: needs a top-level sources list")
    keys = set()
    for s in cfg["sources"]:
        for f in ("key", "name", "kind", "url", "why", "scrape"):
            if f not in s:
                raise ConfigError(f"source {s.get('key', '?')}: missing {f}")
        if s["key"] in keys:
            raise ConfigError(f"duplicate source key {s['key']}")
        keys.add(s["key"])
        if s["kind"] not in KINDS:
            raise ConfigError(f"source {s['key']}: kind {s['kind']} not in {sorted(KINDS)}")
        if not str(s["url"]).startswith("https://"):
            raise ConfigError(f"source {s['key']}: url must be https")
        if not s["scrape"] and not s.get("reason"):
            raise ConfigError(f"source {s['key']}: scrape false needs a reason")
    for row in cfg.get("social") or []:
        if row.get("status") not in SOCIAL_STATUSES or not row.get("reason"):
            raise ConfigError(f"social {row.get('platform', '?')}: needs status in {sorted(SOCIAL_STATUSES)} and a reason")
    cad = cfg.get("cadence") or {}
    if not isinstance(cad.get("anchor"), dt.date) or not isinstance(cad.get("every_days"), int):
        raise ConfigError("cadence needs anchor (date) and every_days (int)")
    return cfg


# ---- gate -------------------------------------------------------------------------------------------------------

def is_due(today, state, anchor, every_days):
    """Due on day 0, 14, 28... after the anchor, unless a run already happened less than every_days-1 days ago."""
    days = (today - anchor).days
    if days < 0 or days % every_days:
        return False
    last = state.get("last_run")
    if last and (today - dt.date.fromisoformat(last)).days < every_days - 1:
        return False
    return True


# ---- polite fetching --------------------------------------------------------------------------------------------

def _urlopen(req, timeout):
    return urllib.request.urlopen(req, timeout=timeout)


class Fetcher:
    def __init__(self, ua, opener=None, sleep=time.sleep, clock=time.monotonic):
        self.ua, self.opener, self.sleep, self.clock = ua, opener or _urlopen, sleep, clock
        self._last, self._robots = {}, {}

    def get(self, url):
        """Return (status, body, final_url). status None on network error. Waits so each host gets >= 1 s."""
        host = urllib.parse.urlparse(url).netloc.lower()
        wait = 1.0 - (self.clock() - self._last.get(host, -1e9))
        if wait > 0:
            self.sleep(wait)
        self._last[host] = self.clock()
        req = urllib.request.Request(url, headers={"User-Agent": self.ua,
                                                   "Accept": "text/html,application/xml,*/*;q=0.8"})
        try:
            with self.opener(req, 20) as r:
                return r.status, r.read(3_000_000), r.geturl()
        except urllib.error.HTTPError as e:
            return e.code, b"", url
        except Exception:
            return None, b"", url

    def robots(self, base):
        """(parser or None, status, body). None parser = blocked: 401/403/429/5xx, network error, or non-text."""
        netloc = urllib.parse.urlparse(base).netloc.lower()
        if netloc not in self._robots:
            st, body, _ = self.get(f"https://{netloc}/robots.txt")
            rp = urllib.robotparser.RobotFileParser()
            if st in (404, 410):
                rp.parse([])
            elif st == 200 and body.lstrip()[:1] != b"<":
                rp.parse(body.decode("utf-8", "replace").splitlines())
            else:
                rp = None
            self._robots[netloc] = (rp, st, body)
        return self._robots[netloc]

    def allowed(self, url):
        rp, _, _ = self.robots(url)
        return bool(rp) and rp.can_fetch(self.ua, url)


# ---- discovery and parsing --------------------------------------------------------------------------------------

def same_site(url, base):
    def root(u):
        h = urllib.parse.urlparse(u).netloc.lower().split(":")[0]
        return h[4:] if h.startswith("www.") else h
    host, rt = root(url), root(base)
    return host == rt or host.endswith("." + rt)


def is_post(url):
    path = urllib.parse.urlparse(url).path
    if SKIP_RE.search(path):
        return False
    if re.match(r"^/\d{4}/\d{2}(/\d{2})?/[^/]+/?$", path):
        return True
    segs = [s for s in path.split("/") if s]
    return any(s in BLOG_SEGS and i < len(segs) - 1 for i, s in enumerate(segs))


def _local(tag):
    return tag.split("}")[-1]


def _child_text(el, name):
    for c in el:
        if _local(c.tag) == name:
            return (c.text or "").strip()
    return None


def sitemap_entries(fetcher, base, robots_sitemaps, max_maps=15):
    """{url: lastmod or None} from sitemaps (robots.txt Sitemap lines, /sitemap.xml, /sitemap_index.xml)."""
    queue = list(dict.fromkeys(robots_sitemaps + [f"{base}/sitemap.xml", f"{base}/sitemap_index.xml"]))
    done, out = set(), {}
    while queue and len(done) < max_maps:
        sm = queue.pop(0)
        if sm in done or not same_site(sm, base):
            continue
        done.add(sm)
        st, body, _ = fetcher.get(sm)
        if st != 200 or not body:
            continue
        try:
            root = ET.fromstring(body)
        except ET.ParseError:
            continue
        for el in root:
            if _local(el.tag) == "sitemap":
                loc = _child_text(el, "loc")
                if loc:
                    queue.append(loc)
            elif _local(el.tag) == "url":
                loc = _child_text(el, "loc")
                if loc:
                    out[loc] = _child_text(el, "lastmod")
    return out


def wp_rest_entries(fetcher, base, per_page=100):
    """{url: modified date or None} from the WordPress REST posts endpoint (same site only). {} if not WordPress."""
    st, body, _ = fetcher.get(f"{base}/wp-json/wp/v2/posts?per_page={per_page}&_fields=link,modified")
    if st != 200 or not body:
        return {}
    try:
        items = json.loads(body)
    except ValueError:
        return {}
    if not isinstance(items, list):
        return {}
    out = {}
    for x in items:
        link = x.get("link") if isinstance(x, dict) else None
        if link and same_site(link, base):
            out[link] = (x.get("modified") or "")[:10] or None
    return out


def index_entries(fetcher, base, index_path="/blog"):
    """{url: None} for same-site links on the blog index page. Used only when sitemaps and REST give nothing."""
    st, body, _ = fetcher.get(f"{base}{index_path}")
    if st != 200 or not body:
        return {}
    out = {}
    for h in re.findall(rb'href="([^"#?]+)"', body):
        u = urllib.parse.urljoin(base + "/", h.decode("utf-8", "replace"))
        if u.startswith("http") and same_site(u, base):
            out[u.rstrip("/")] = None
    return out


class _Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.skip, self.parts, self.title, self.meta, self._in_title = 0, [], "", {}, False

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag in SKIP_TAGS:
            self.skip += 1
        elif tag == "title":
            self._in_title = True
        elif tag == "meta":
            k = (a.get("property") or a.get("name") or "").lower()
            if k:
                self.meta[k] = a.get("content") or ""
        elif tag == "time" and a.get("datetime"):
            self.meta.setdefault("time", a["datetime"])
        if tag in BLOCK_TAGS:
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in SKIP_TAGS and self.skip:
            self.skip -= 1
        elif tag == "title":
            self._in_title = False

    def handle_data(self, data):
        if self._in_title:
            self.title += data
        elif not self.skip:
            self.parts.append(data)


def parse_page(markup, max_chars):
    p = _Page()
    p.feed(markup)
    text = re.sub(r"[ \t\r\f\v]+", " ", "".join(p.parts))
    text = re.sub(r"\n\s*\n+", "\n\n", text).strip()[:max_chars]
    title = p.title.strip() or p.meta.get("og:title", "")
    date = None
    for cand in (p.meta.get("article:published_time"), p.meta.get("og:published_time"),
                 p.meta.get("date"), p.meta.get("time")):
        m = re.search(r"\d{4}-\d{2}-\d{2}", cand or "")
        if m:
            date = m.group(0)
            break
    if not date:
        m = re.search(r'"datePublished"\s*:\s*"(\d{4}-\d{2}-\d{2})', markup)
        date = m.group(1) if m else None
    return {"title": title, "published": date, "text": text}


def canon(url):
    u = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit((u.scheme, u.netloc.lower(), u.path.rstrip("/") or "/", "", ""))


def item_id(url):
    return hashlib.sha256(canon(url).encode()).hexdigest()[:16]


def plant_regex(terms):
    alts = "|".join(re.escape(t) for t in sorted(terms, key=len, reverse=True))
    return re.compile(rf"\b(?:{alts})\b", re.I)


# ---- scrape -----------------------------------------------------------------------------------------------------

def scrape_source(src, cfg, fetcher, seen, fetched_at, plant_re):
    rep = {"source": src["key"], "kind": src["kind"], "status": "ok", "reason": None, "discovered": 0,
           "already_seen": 0, "blocked_robots": 0, "thin": 0, "errors": 0, "new": 0, "no_sitemap": False}
    rows = []
    if not src["scrape"]:
        rep.update(status="not_scraped", reason=src["reason"])
        return rep, rows
    base = str(src["url"]).rstrip("/")
    rp, st, body = fetcher.robots(base)
    if rp is None:
        rep.update(status="blocked_robots", reason="robots.txt unreachable" if st is None else f"robots.txt HTTP {st}")
        return rep, rows
    robots_sitemaps = [l.split(":", 1)[1].strip() for l in body.decode("utf-8", "replace").splitlines()
                       if l.lower().startswith("sitemap:")]
    # Discovery order: sitemaps, then WordPress REST posts, then the blog index page links.
    posts, via = [], None
    for name, finder in (("sitemap", lambda: sitemap_entries(fetcher, base, robots_sitemaps)),
                         ("wp-rest", lambda: wp_rest_entries(fetcher, base)),
                         ("index", lambda: index_entries(fetcher, base))):
        entries = finder()
        posts = [(u, lm) for u, lm in entries.items() if same_site(u, base) and is_post(u)]
        if posts:
            via = name
            break
    if not posts:
        rep.update(status="no_sitemap", reason="no sitemap, WordPress REST or blog index with post URLs", no_sitemap=True)
        return rep, rows
    rep["discovered"] = len(posts)
    rep["discovered_via"] = via
    for url, lastmod in sorted(posts, key=lambda x: x[1] or "", reverse=True):
        if len(rows) >= cfg["limits"]["max_new_per_source"]:
            break
        iid = item_id(url)
        if iid in seen:
            rep["already_seen"] += 1
            continue
        if not fetcher.allowed(url):
            rep["blocked_robots"] += 1
            continue
        code, page_body, _ = fetcher.get(url)
        if code != 200:
            rep["errors"] += 1
            continue
        page = parse_page(page_body.decode("utf-8", "replace"), cfg["limits"]["max_text_chars"])
        if len(page["text"]) < cfg["limits"]["min_text_chars"]:
            rep["thin"] += 1
            continue
        seen.add(iid)
        rows.append({"id": iid, "source_key": src["key"], "source_name": src["name"], "kind": src["kind"],
                     "url": canon(url), "title": page["title"], "published": page["published"] or lastmod,
                     "fetched_at": fetched_at, "text": page["text"],
                     "plant_related": bool(plant_re.search(page["title"] + " " + page["text"][:4000])),
                     "licence": "third-party, all rights reserved: private analysis only",
                     "private_only": True, "robots_ok": True})
    rep["new"] = len(rows)
    return rep, rows


# ---- engagement (public YouTube view counts, official API, only with a key) -------------------------------------

def youtube_engagement(cfg, fetcher, api_key, today, plant_re):
    yt = cfg.get("youtube") or {}
    chans = yt.get("channel_ids") or []
    if not chans:
        return {"status": "no_channel_ids", "reason": "youtube.channel_ids is empty"}, []
    if not api_key:
        return {"status": "needs_api_key", "reason": "YOUTUBE_API_KEY not set"}, []
    cutoff = (today - dt.timedelta(days=yt.get("lookback_days", 180))).isoformat()
    rows, errors = [], 0

    def call(path, params):
        nonlocal errors
        q = urllib.parse.urlencode({**params, "key": api_key})
        code, body, _ = fetcher.get(f"{YT_API}/{path}?{q}")
        if code != 200:
            errors += 1  # the URL carries the key: never put it in the report
            return None
        return json.loads(body)

    for ch in chans:
        j = call("channels", {"part": "contentDetails", "id": ch})
        if not j or not j.get("items"):
            continue
        uploads = j["items"][0]["contentDetails"]["relatedPlaylists"]["uploads"]
        pl = call("playlistItems", {"part": "contentDetails", "playlistId": uploads, "maxResults": 50}) or {}
        ids = [i["contentDetails"]["videoId"] for i in pl.get("items", [])]
        if not ids:
            continue
        vids = call("videos", {"part": "snippet,statistics", "id": ",".join(ids)}) or {}
        for v in vids.get("items", []):
            sn, stt = v.get("snippet", {}), v.get("statistics", {})
            if (sn.get("publishedAt") or "")[:10] < cutoff:
                continue
            text = sn.get("title", "") + " " + sn.get("description", "")[:2000]
            rows.append({"platform": "youtube", "channel_id": ch, "video_id": v["id"],
                         "url": f"https://www.youtube.com/watch?v={v['id']}", "title": sn.get("title", ""),
                         "published": (sn.get("publishedAt") or "")[:10],
                         "views": int(stt.get("viewCount", 0)), "likes": int(stt.get("likeCount", 0)),
                         "comments": int(stt.get("commentCount", 0)),
                         "plant_related": bool(plant_re.search(text))})
    status = "ok" if not errors else "partial_api_errors"
    return {"status": status, "reason": f"{errors} API calls failed" if errors else None, "videos": len(rows)}, rows


# ---- run --------------------------------------------------------------------------------------------------------

def read_jsonl(path):
    if not path.exists():
        return []
    return [json.loads(l) for l in path.read_text().splitlines() if l.strip()]


def append_jsonl(path, rows):
    if not rows:
        return
    with open(path, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")


def digest(today, status, reports, rows, eng_report, eng_rows, social, top_n):
    out = [f"# Industry intel {today.isoformat()} ({status})", "", "## Sources"]
    for r in reports:
        extra = f" ({r['reason']})" if r.get("reason") else ""
        out.append(f"- {r['source']} [{r['kind']}]: {r['status']}{extra}; new {r['new']}, "
                   f"robots-blocked {r['blocked_robots']}, errors {r['errors']}, thin {r['thin']}")
    out += ["", "## New pages"]
    for r in sorted(rows, key=lambda x: (x["source_key"], x["published"] or "")):
        flag = " [plant]" if r["plant_related"] else ""
        out.append(f"- {r['published'] or 'undated'} {r['source_key']}: {r['title']}{flag} <{r['url']}>")
    out += ["", f"## Engagement (YouTube): {eng_report['status']}"]
    if eng_report.get("reason"):
        out.append(f"- {eng_report['reason']}")
    top = sorted([e for e in eng_rows if e["plant_related"]], key=lambda e: e["views"], reverse=True)[:top_n]
    for e in top:
        out.append(f"- {e['views']} views, {e['likes']} likes: {e['title']} <{e['url']}>")
    out += ["", "## Platforms not scraped"]
    out += [f"- {s['platform']}: {s['status']}. {s['reason']}" for s in social]
    return "\n".join(out) + "\n"


def run_intel(brand_dir, store, fetcher, today, *, dry=False, force=False, api_key=None):
    cfg = load_sources(brand_dir / "industry-sources.yml")
    state_path = store / "state.json"
    state = json.loads(state_path.read_text()) if state_path.exists() else {}
    due = is_due(today, state, cfg["cadence"]["anchor"], cfg["cadence"]["every_days"])
    if not due and not force and not dry:
        return {"status": "not_due", "today": today.isoformat(), "last_run": state.get("last_run")}
    profile = yaml.safe_load((brand_dir / "profile.yml").read_text())
    fetcher.ua = f"{profile['user_agent']}/1.0 (industry-intel; respects robots.txt)"
    seen = {r["id"] for r in read_jsonl(store / "items.jsonl")}
    fetched_at = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    plant_re = plant_regex(cfg.get("plant_terms", []))
    reports, rows = [], []
    for src in cfg["sources"]:
        rep, new = scrape_source(src, cfg, fetcher, seen, fetched_at, plant_re)
        reports.append(rep)
        rows += new
    eng_report, eng_rows = youtube_engagement(cfg, fetcher, api_key, today, plant_re)
    scraped = [r for r in reports if r["status"] in ("ok", "no_sitemap", "blocked_robots")]
    if not scraped:
        status = "error"
    elif all(r["status"] == "blocked_robots" for r in scraped):
        status = "all_blocked"
    else:
        status = "ok"
    text = digest(today, status, reports, rows, eng_report, eng_rows, cfg.get("social") or [],
                  cfg.get("youtube", {}).get("top_n", 10))
    summary = {"status": status, "today": today.isoformat(), "due": due, "dry_run": dry,
               "new_pages": len(rows), "sources": [{k: r[k] for k in ("source", "status", "reason", "discovered",
                                                                     "new", "blocked_robots", "errors", "thin")}
                                                  for r in reports],
               "engagement": eng_report, "social": [s["platform"] + ":" + s["status"] for s in cfg.get("social") or []]}
    if dry:
        summary["digest_preview"] = text[:1500]
        return summary
    store.mkdir(parents=True, exist_ok=True)
    append_jsonl(store / "items.jsonl", rows)
    append_jsonl(store / "engagement.jsonl", [{**e, "run": today.isoformat()} for e in eng_rows])
    (store / f"digest-{today.isoformat()}.md").write_text(text, encoding="utf-8")
    state_path.write_text(json.dumps({"last_run": today.isoformat(), "last_status": status,
                                      "runs": state.get("runs", 0) + 1}, indent=2))
    return summary


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--brand", required=True)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--today", help="YYYY-MM-DD override (tests)")
    ap.add_argument("--store-dir", help="override the store directory (tests)")
    a = ap.parse_args(argv)
    brand_dir = BRANDS / a.brand
    if not (brand_dir / "industry-sources.yml").exists():
        print(json.dumps({"status": "skipped", "reason": "no industry-sources.yml", "brand": a.brand}))
        return 0
    try:
        cfg = load_sources(brand_dir / "industry-sources.yml")
    except ConfigError as e:
        print(f"industry_intel: {e}", file=sys.stderr)
        return 2
    store = Path(a.store_dir or cfg["store_dir"]).expanduser()
    today = dt.date.fromisoformat(a.today) if a.today else dt.datetime.now(dt.timezone.utc).date()
    import os
    fetcher = Fetcher(ua="")
    summary = run_intel(brand_dir, store, fetcher, today, dry=a.dry_run, force=a.force,
                        api_key=os.environ.get("YOUTUBE_API_KEY"))
    print(json.dumps(summary, indent=2, ensure_ascii=False))
    return 1 if summary.get("status") == "error" else 0


if __name__ == "__main__":
    sys.exit(main())
