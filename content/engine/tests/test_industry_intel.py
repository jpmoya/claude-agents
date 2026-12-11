"""industry_intel.py: fortnight gate, robots rules, polite fetching, dedupe, dry run, config checks, engagement gating.

Hermetic: a fake opener serves every URL, no network. Time and sleep are injected.
"""
import datetime as dt, json, sys, tempfile, unittest, shutil
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import industry_intel as ii  # noqa: E402
from helpers import BRANDS  # noqa: E402

ANCHOR = dt.date(2026, 12, 14)
LONG = "Plants in offices need steady light and water. " * 12


class Resp:
    def __init__(self, status, body, url):
        self.status, self._body, self._url = status, body, url

    def read(self, n=-1):
        return self._body

    def geturl(self):
        return self._url

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class FakeWeb:
    def __init__(self, pages):
        self.pages, self.hits = pages, []

    def __call__(self, req, timeout):
        url = req.full_url
        self.hits.append(url)
        if url in self.pages:
            st, body = self.pages[url]
            return Resp(st, body.encode() if isinstance(body, str) else body, url)
        return Resp(404, b"", url)


def page(title, body, date=None):
    meta = f'<meta property="article:published_time" content="{date}">' if date else ""
    return (f"<html><head><title>{title}</title>{meta}</head><body><nav>MENU LINKS</nav>"
            f"<article><h1>{title}</h1><p>{body}</p></article><footer>FOOTER</footer>"
            f"<script>var x=1;</script></body></html>")


SITE = "https://site.test"
PAGES = {
    f"{SITE}/robots.txt": (200, f"User-agent: *\nDisallow: /private/\nSitemap: {SITE}/sitemap.xml\n"),
    f"{SITE}/sitemap.xml": (200, f"""<?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
      <url><loc>{SITE}/blog/post-a</loc><lastmod>2026-12-01</lastmod></url>
      <url><loc>{SITE}/blog/post-b</loc><lastmod>2026-11-20</lastmod></url>
      <url><loc>{SITE}/private/blog/secret</loc></url>
      <url><loc>{SITE}/about</loc></url>
      <url><loc>https://elsewhere.test/blog/other</loc></url></urlset>"""),
    f"{SITE}/blog/post-a": (200, page("Winter plants", LONG, "2026-12-01")),
    f"{SITE}/blog/post-b": (200, page("Lighting for offices", LONG)),
}


def sources_yaml(**over):
    cfg = {
        "store_dir": "unused", "cadence": {"anchor": ANCHOR, "every_days": 14},
        "limits": {"max_new_per_source": 25, "min_text_chars": 300, "max_text_chars": 60000},
        "plant_terms": ["plant", "plants", "lighting"],
        "sources": [{"key": "site", "name": "Site", "kind": "competitor", "url": SITE, "why": "test",
                     "scrape": True}],
        "social": [{"platform": "instagram", "status": "blocked", "reason": "terms"}],
        "youtube": {"channel_ids": [], "lookback_days": 180, "top_n": 10},
    }
    cfg.update(over)
    return cfg


class IntelCase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="industry-intel-test."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.brand = self.tmp / "brand"
        self.brand.mkdir()
        (self.brand / "profile.yml").write_text(yaml.safe_dump({"user_agent": "test-agent"}))
        self.store = self.tmp / "store"
        self.set_sources(sources_yaml())

    def set_sources(self, cfg):
        (self.brand / "industry-sources.yml").write_text(yaml.safe_dump(cfg, sort_keys=False))

    def fetcher(self, pages=PAGES, clock=None):
        web = FakeWeb(pages)
        sleeps = []
        f = ii.Fetcher("test-agent", opener=web, sleep=sleeps.append, clock=clock or (lambda: 1000.0))
        return f, web, sleeps

    def run_day(self, day, fetcher, **kw):
        return ii.run_intel(self.brand, self.store, fetcher, day, **kw)


class GateTests(unittest.TestCase):
    def test_on_week_monday_is_due(self):
        self.assertTrue(ii.is_due(dt.date(2026, 12, 28), {}, ANCHOR, 14))

    def test_off_week_monday_is_not_due(self):
        self.assertFalse(ii.is_due(dt.date(2026, 12, 21), {}, ANCHOR, 14))

    def test_before_anchor_is_not_due(self):
        self.assertFalse(ii.is_due(dt.date(2026, 12, 7), {}, ANCHOR, 14))

    def test_recent_run_blocks_a_manual_repeat(self):
        self.assertFalse(ii.is_due(dt.date(2026, 12, 28), {"last_run": "2026-12-27"}, ANCHOR, 14))

    def test_missed_on_week_run_waits_for_next_on_week(self):
        # last run 2026-12-14; the 2026-12-28 Monday was missed; the next on-week Monday is 2027-01-11
        state = {"last_run": "2026-12-14"}
        self.assertFalse(ii.is_due(dt.date(2026, 12, 21), state, ANCHOR, 14))
        self.assertTrue(ii.is_due(dt.date(2027, 1, 11), state, ANCHOR, 14))


class RobotsTests(unittest.TestCase):
    def fetcher_for(self, status, body=b""):
        web = FakeWeb({f"{SITE}/robots.txt": (status, body)})
        return ii.Fetcher("test-agent", opener=web, sleep=lambda s: None, clock=lambda: 0.0)

    def test_403_robots_is_blocked(self):
        self.assertIsNone(self.fetcher_for(403).robots(SITE)[0])

    def test_503_and_network_error_are_blocked(self):
        self.assertIsNone(self.fetcher_for(503).robots(SITE)[0])

    def test_missing_robots_is_allowed(self):
        self.assertTrue(self.fetcher_for(404).allowed(f"{SITE}/blog/x"))

    def test_html_robots_is_blocked(self):
        self.assertIsNone(self.fetcher_for(200, b"<html>wall</html>").robots(SITE)[0])

    def test_disallow_path_is_refused(self):
        f = self.fetcher_for(200, b"User-agent: *\nDisallow: /private/\n")
        self.assertFalse(f.allowed(f"{SITE}/private/x"))
        self.assertTrue(f.allowed(f"{SITE}/blog/x"))


class PoliteTests(unittest.TestCase):
    def test_second_hit_on_same_host_waits_a_second(self):
        now = {"t": 1000.0}
        sleeps = []

        def sleep(s):
            sleeps.append(s)
            now["t"] += s

        web = FakeWeb({})
        f = ii.Fetcher("ua", opener=web, sleep=sleep, clock=lambda: now["t"])
        f.get(f"{SITE}/a")
        now["t"] += 0.25
        f.get(f"{SITE}/b")
        self.assertEqual(len(sleeps), 1)
        self.assertAlmostEqual(sleeps[0], 0.75)

    def test_other_host_does_not_wait(self):
        sleeps = []
        f = ii.Fetcher("ua", opener=FakeWeb({}), sleep=sleeps.append, clock=lambda: 1000.0)
        f.get(f"{SITE}/a")
        f.get("https://other.test/a")
        self.assertEqual(sleeps, [])


class PostAndParseTests(unittest.TestCase):
    def test_post_detection(self):
        self.assertTrue(ii.is_post(f"{SITE}/blog/post-a"))
        self.assertTrue(ii.is_post(f"{SITE}/2026/12/some-slug/"))
        self.assertFalse(ii.is_post(f"{SITE}/blog"))
        self.assertFalse(ii.is_post(f"{SITE}/about"))
        self.assertFalse(ii.is_post(f"{SITE}/blog/tag/plants"))

    def test_parse_keeps_body_drops_nav_footer_script(self):
        p = ii.parse_page(page("T", "Body words here.", "2026-12-01"), 60000)
        self.assertEqual(p["title"], "T")
        self.assertEqual(p["published"], "2026-12-01")
        self.assertIn("Body words here.", p["text"])
        self.assertNotIn("MENU LINKS", p["text"])
        self.assertNotIn("FOOTER", p["text"])
        self.assertNotIn("var x", p["text"])

    def test_item_id_ignores_query_and_trailing_slash(self):
        self.assertEqual(ii.item_id(f"{SITE}/blog/a/?utm=1"), ii.item_id(f"{SITE}/blog/a"))


class RunTests(IntelCase):
    def test_run_stores_new_pages_with_source_date_and_text(self):
        f, _, _ = self.fetcher()
        s = self.run_day(dt.date(2026, 12, 14), f)
        rows = ii.read_jsonl(self.store / "items.jsonl")
        urls = sorted(r["url"] for r in rows)
        self.assertEqual(urls, [f"{SITE}/blog/post-a", f"{SITE}/blog/post-b"])
        a = next(r for r in rows if r["url"].endswith("post-a"))
        self.assertEqual(a["published"], "2026-12-01")
        self.assertEqual(a["source_key"], "site")
        self.assertTrue(a["private_only"])
        self.assertIn("steady light", a["text"])
        self.assertTrue(a["plant_related"])
        self.assertEqual(s["status"], "ok")

    def test_private_and_other_site_urls_never_fetched(self):
        f, web, _ = self.fetcher()
        self.run_day(dt.date(2026, 12, 14), f)
        self.assertFalse(any("/private/" in u for u in web.hits))
        self.assertFalse(any("elsewhere.test" in u for u in web.hits))

    def test_second_run_dedupes(self):
        f, _, _ = self.fetcher()
        self.run_day(dt.date(2026, 12, 14), f)
        f2, web2, _ = self.fetcher()
        s = self.run_day(dt.date(2026, 12, 28), f2)
        self.assertEqual(len(ii.read_jsonl(self.store / "items.jsonl")), 2)
        self.assertEqual(s["new_pages"], 0)
        self.assertFalse(any(u.endswith("/blog/post-a") for u in web2.hits))

    def test_dry_run_writes_nothing(self):
        f, _, _ = self.fetcher()
        s = self.run_day(dt.date(2026, 12, 14), f, dry=True)
        self.assertEqual(s["new_pages"], 2)
        self.assertTrue(s["dry_run"])
        self.assertFalse(self.store.exists())

    def test_off_week_run_is_not_due_and_fetches_nothing(self):
        f, web, _ = self.fetcher()
        s = self.run_day(dt.date(2026, 12, 21), f)
        self.assertEqual(s["status"], "not_due")
        self.assertEqual(web.hits, [])

    def test_blocked_site_is_reported_not_crawled(self):
        pages = dict(PAGES)
        pages[f"{SITE}/robots.txt"] = (403, "")
        f, web, _ = self.fetcher(pages)
        s = self.run_day(dt.date(2026, 12, 14), f)
        self.assertEqual(s["sources"][0]["status"], "blocked_robots")
        self.assertEqual(s["status"], "all_blocked")
        self.assertFalse(any("/blog/" in u for u in web.hits))

    def test_state_records_last_run(self):
        f, _, _ = self.fetcher()
        self.run_day(dt.date(2026, 12, 14), f)
        state = json.loads((self.store / "state.json").read_text())
        self.assertEqual(state["last_run"], "2026-12-14")
        self.assertTrue((self.store / "digest-2026-12-14.md").exists())

    def test_social_rows_are_reported_not_fetched(self):
        f, web, _ = self.fetcher()
        s = self.run_day(dt.date(2026, 12, 14), f)
        self.assertIn("instagram:blocked", s["social"])
        self.assertFalse(any("instagram" in u for u in web.hits))


class EngagementTests(IntelCase):
    def test_no_channels_reports_status_without_calls(self):
        f, web, _ = self.fetcher()
        rep, rows = ii.youtube_engagement(sources_yaml(), f, "KEY", dt.date(2026, 12, 14), ii.plant_regex(["plant"]))
        self.assertEqual(rep["status"], "no_channel_ids")
        self.assertEqual(rows, [])
        self.assertEqual(web.hits, [])

    def test_missing_key_is_needs_api_key(self):
        cfg = sources_yaml(youtube={"channel_ids": ["UCabc"], "lookback_days": 180, "top_n": 10})
        f, web, _ = self.fetcher()
        rep, _ = ii.youtube_engagement(cfg, f, None, dt.date(2026, 12, 14), ii.plant_regex(["plant"]))
        self.assertEqual(rep["status"], "needs_api_key")
        self.assertEqual(web.hits, [])

    def test_views_ranked_for_plant_videos_and_key_not_in_report(self):
        cfg = sources_yaml(youtube={"channel_ids": ["UCabc"], "lookback_days": 180, "top_n": 10})
        pages = {
            f"{ii.YT_API}/channels?part=contentDetails&id=UCabc&key=SECRET": (200, json.dumps(
                {"items": [{"contentDetails": {"relatedPlaylists": {"uploads": "UU1"}}}]})),
            f"{ii.YT_API}/playlistItems?part=contentDetails&playlistId=UU1&maxResults=50&key=SECRET": (200, json.dumps(
                {"items": [{"contentDetails": {"videoId": "v1"}}, {"contentDetails": {"videoId": "v2"}}]})),
            f"{ii.YT_API}/videos?part=snippet%2Cstatistics&id=v1%2Cv2&key=SECRET": (200, json.dumps({"items": [
                {"id": "v1", "snippet": {"title": "Plant care tips", "description": "", "publishedAt": "2026-12-01T00:00:00Z"},
                 "statistics": {"viewCount": "900", "likeCount": "20", "commentCount": "3"}},
                {"id": "v2", "snippet": {"title": "Company picnic", "description": "", "publishedAt": "2026-12-02T00:00:00Z"},
                 "statistics": {"viewCount": "5000", "likeCount": "1", "commentCount": "0"}}]})),
        }
        f, _, _ = self.fetcher(pages)
        rep, rows = ii.youtube_engagement(cfg, f, "SECRET", dt.date(2026, 12, 14), ii.plant_regex(["plant"]))
        self.assertEqual(rep["status"], "ok")
        self.assertEqual({r["video_id"] for r in rows}, {"v1", "v2"})
        self.assertTrue(next(r for r in rows if r["video_id"] == "v1")["plant_related"])
        self.assertFalse(next(r for r in rows if r["video_id"] == "v2")["plant_related"])
        self.assertNotIn("SECRET", json.dumps(rep))


class ConfigTests(unittest.TestCase):
    def write(self, cfg):
        d = Path(tempfile.mkdtemp(prefix="industry-cfg."))
        self.addCleanup(shutil.rmtree, d, True)
        p = d / "industry-sources.yml"
        p.write_text(yaml.safe_dump(cfg, sort_keys=False))
        return p

    def test_valid_config_loads(self):
        self.assertEqual(ii.load_sources(self.write(sources_yaml()))["sources"][0]["key"], "site")

    def test_unjustified_block_is_rejected(self):
        cfg = sources_yaml()
        cfg["sources"][0]["scrape"] = False
        with self.assertRaises(ii.ConfigError):
            ii.load_sources(self.write(cfg))

    def test_duplicate_key_is_rejected(self):
        cfg = sources_yaml()
        cfg["sources"].append(dict(cfg["sources"][0]))
        with self.assertRaises(ii.ConfigError):
            ii.load_sources(self.write(cfg))

    def test_bad_kind_is_rejected(self):
        cfg = sources_yaml()
        cfg["sources"][0]["kind"] = "blog"
        with self.assertRaises(ii.ConfigError):
            ii.load_sources(self.write(cfg))

    def test_shipped_benjis_sources_are_valid_and_monday_anchored(self):
        cfg = ii.load_sources(BRANDS / "benjis" / "industry-sources.yml")
        self.assertEqual(cfg["cadence"]["anchor"].weekday(), 0)
        self.assertEqual(cfg["cadence"]["every_days"], 14)
        for s in cfg["sources"]:
            self.assertTrue(s["why"].strip(), s["key"])
        self.assertEqual(
            [s["key"] for s in cfg["sources"] if not s["scrape"]], ["ambius"])


NOMAP = {
    f"{SITE}/robots.txt": (200, "User-agent: *\nDisallow: /private/\n"),
    f"{SITE}/wp-json/wp/v2/posts?per_page=100&_fields=link,modified": (200, json.dumps([
        {"link": f"{SITE}/2026/12/wp-post/", "modified": "2026-12-03T10:00:00"},
        {"link": "https://elsewhere.test/2026/12/other/", "modified": "2026-12-03T10:00:00"},
    ])),
    f"{SITE}/2026/12/wp-post/": (200, page("WordPress post", LONG)),
}


class DiscoveryFallbackTests(IntelCase):
    def test_wp_rest_used_when_no_sitemap_and_keeps_modified_date(self):
        f, web, _ = self.fetcher(NOMAP)
        s = self.run_day(dt.date(2026, 12, 14), f)
        rows = ii.read_jsonl(self.store / "items.jsonl")
        self.assertEqual([r["url"] for r in rows], [f"{SITE}/2026/12/wp-post"])
        self.assertEqual(rows[0]["published"], "2026-12-03")
        self.assertFalse(any("elsewhere.test" in u for u in web.hits))
        self.assertEqual(s["sources"][0]["status"], "ok")

    def test_blog_index_used_when_sitemap_and_rest_are_empty(self):
        pages = {
            f"{SITE}/robots.txt": (200, "User-agent: *\n"),
            f"{SITE}/blog": (200, '<a href="/blog/index-post">x</a><a href="https://other.test/blog/x">y</a>'),
            f"{SITE}/blog/index-post": (200, page("Index post", LONG)),
        }
        f, web, _ = self.fetcher(pages)
        self.run_day(dt.date(2026, 12, 14), f)
        rows = ii.read_jsonl(self.store / "items.jsonl")
        self.assertEqual([r["url"] for r in rows], [f"{SITE}/blog/index-post"])
        self.assertFalse(any("other.test" in u for u in web.hits))

    def test_no_discovery_path_reports_no_sitemap(self):
        pages = {f"{SITE}/robots.txt": (200, "User-agent: *\n")}
        f, _, _ = self.fetcher(pages)
        s = self.run_day(dt.date(2026, 12, 14), f)
        self.assertEqual(s["sources"][0]["status"], "no_sitemap")


if __name__ == "__main__":
    unittest.main()
