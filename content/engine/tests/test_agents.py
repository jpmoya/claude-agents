"""AC 2.3 / 2.4: brand rules removed from the blog agents now live in the benjis profile or rules file."""
import re, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import BRANDS, ENGINE, REPO, TESTS, EngineCase  # noqa: E402

PRE = TESTS / "fixtures/pre-873"
AGENTS = ("blog-writer.md", "blog-publisher.md")
TOP = ("Load the brand profile: `content/engine/profile.py <brand>` and `content/brands/<brand>/rules.md`; "
       "the brand comes from the run prompt")
BRAND_WORDS = re.compile(r"benji|toronto|vancouver|madrid|newwebsite|1LjioGV48XSVPXTtvBET3|40\+ years|500\+|"
                         r"care visit|refresh visit|Talk to", re.I)

# EVERY line removed from the pre-#873 agents: (agent, a phrase of the removed line, where it lives now, a phrase
# that must be there). Where: profile.yml / rules.md (a brand rule moved out), or agent (mechanism reworded in place
# to reference the profile). The PR body carries the same table.
INVENTORY = [
    ("blog-writer.md", "description: Writes one Benji's blog post", "profile.yml", "display_name: \"Benji's\""),
    ("blog-writer.md", "Toronto and GTA, Vancouver new in 2026", "rules.md", "Toronto and the GTA, Vancouver new in 2026"),
    ("blog-writer.md", "Benji's angle", "rules.md", "Benji's angle"),
    ("blog-writer.md", "`benjis-content-engine/docs/research/seed-insights.md`", "profile.yml",
     "seed_file: benjis-content-engine/docs/research/seed-insights.md"),
    ("blog-writer.md", "`benjis-content-engine/docs/brand/tone-of-voice.md`", "profile.yml",
     "tone_file: benjis-content-engine/docs/brand/tone-of-voice.md"),
    ("blog-writer.md", "`benjis-newwebsite/.claude/rules/blog-content.md`", "profile.yml",
     "site_rules_file: benjis-newwebsite/.claude/rules/blog-content.md"),
    ("blog-writer.md", "`benjis-newwebsite/content/blog/`", "profile.yml", "posts_dir: content/blog"),
    ("blog-writer.md", "Benji's own service experience", "rules.md", "Benji's own service experience"),
    ("blog-writer.md", "Live plants get \"care visits\"; artificial plants get \"refresh visits\"", "rules.md",
     "Live plants get \"care visits\"; artificial plants get \"refresh visits\""),
    ("blog-writer.md", "Artificial plants and green walls: Toronto-only", "rules.md",
     "Artificial plants and green walls: Toronto-only; no fire-rated, certified, or UV-protected claims"),
    ("blog-writer.md", "only \"40+ years in business\" and \"500+ spaces serviced\"", "rules.md",
     "only \"40+ years in business\" and \"500+ spaces serviced\""),
    ("blog-writer.md", "Pick the one live page on benjis.com", "profile.yml", "service_links:"),
    ("blog-writer.md", "`/green-walls-toronto`, `/artificial-plants-toronto`", "profile.yml", "- /services/artificial-plants"),
    ("blog-writer.md", "Artificial plants and green walls: only link the Toronto pages", "rules.md",
     "only link the Toronto pages"),
    ("blog-writer.md", "says how Benji's team helps", "rules.md", "how Benji's team helps"),
    ("blog-writer.md", "`[Talk to Benji's about plant maintenance →](/services/plant-maintenance)`", "profile.yml",
     "label: \"Talk to Benji's about [service] →\""),
    ("blog-writer.md", "\"40+ years\" and \"500+ spaces serviced\" only as credentials", "rules.md",
     "only \"40+ years in business\" and \"500+ spaces serviced\""),
    ("blog-writer.md", "Write the draft to `benjis-newwebsite/content/blog/<slug>.mdx`", "profile.yml",
     "clone: ~/dev/benjis-newwebsite"),
    ("blog-writer.md", "today's date (Vancouver timezone)", "profile.yml", "post_date: America/Vancouver"),
    ("blog-publisher.md", "Use `www`, because the apex redirects", "rules.md", "use `www`, because the apex redirects"),
    ("blog-publisher.md", "--repo jpmoya/benjis-newwebsite", "profile.yml", "repo: Benjis-Plants/benjis-newwebsite"),
    ("blog-publisher.md", "The only agent that prepares Benji's blog content", "profile.yml", "display_name: \"Benji's\""),
    ("blog-publisher.md", "Benji's photos first, then free Unsplash", "profile.yml", "stock_policy: unsplash-fallback"),
    ("blog-publisher.md", "The closing line is one `Talk to Benji's about [service] →`", "profile.yml",
     "label: \"Talk to Benji's about [service] →\""),
    ("blog-publisher.md", "Benji's photos come first. Unsplash is allowed under this rule only.", "profile.yml",
     "hero: brand-photos-first"),
    ("blog-publisher.md", "Stock is never presented as Benji's work, sites or clients.", "rules.md",
     "Stock is never presented as Benji's work, sites or clients"),
    ("blog-publisher.md", "`# hero: <benjis-drive:FILE_ID", "rules.md", "benjis-drive:FILE_ID"),
    ("blog-publisher.md", "read their source from the Unsplash credit line in the body (stock) or treat them as Benji's",
     "rules.md", "treat them as Benji's"),
    ("blog-publisher.md", "Quarter = calendar quarter of the post's `date` (Vancouver timezone)", "profile.yml",
     "post_date: America/Vancouver"),
    ("blog-publisher.md", "Drive folder `1LjioGV48XSVPXTtvBET3-fZyCHsISPzg`", "profile.yml",
     "drive_folder_id: 1LjioGV48XSVPXTtvBET3-fZyCHsISPzg"),
    ("blog-publisher.md", "relevance is at least 0.60 for a service post", "profile.yml", "own_photo_service_post: 0.60"),
    ("blog-publisher.md", "at least 0.70 for a seasonal or educational post", "profile.yml", "own_photo_other_post: 0.70"),
    ("blog-publisher.md", "stock share this quarter is under 40%", "profile.yml", "stock_max_quarter_share: 0.40"),
    ("blog-publisher.md", "an Unsplash candidate with relevance at least 0.75", "profile.yml", "stock: 0.75"),
    ("blog-publisher.md", "Benji's photos: download with `download_file_content`", "rules.md",
     "Brand photos: download with `download_file_content`"),
    ("blog-publisher.md", "scenes that are Toronto-neutral", "rules.md", "Toronto-neutral (no recognizable city landmark or skyline)"),
    ("blog-publisher.md", "Alt text must never mention Benji's, a client, Toronto, Vancouver or \"our\"", "profile.yml",
     "banned_words: [\"benji's\", \"benjis\", \"our\", \"toronto\", \"vancouver\"]"),
    ("blog-publisher.md", "Confirm `date` is today or earlier (Vancouver timezone)", "profile.yml",
     "post_date: America/Vancouver"),
    ("blog-publisher.md", "https://www.benjis.com<path>", "profile.yml", "domain: https://www.benjis.com"),
    ("blog-publisher.md", "no artificial-plant claims outside Toronto", "rules.md", "no artificial-plant claims outside Toronto"),
    ("blog-publisher.md", "into `main` in `benjis-newwebsite`", "profile.yml", "repo: Benjis-Plants/benjis-newwebsite"),
    ("blog-publisher.md", "https://www.benjis.com/blog/<slug>", "profile.yml", "blog_path: /blog"),
    ("blog-publisher.md", "the macOS Keychain (`buffer-benjis`)", "profile.yml", "token_keychain: buffer-benjis"),
    ("blog-publisher.md", "Draft per connected channel (Facebook, LinkedIn, Instagram)", "profile.yml", "- service: instagram"),
    ("blog-publisher.md", "Slots, both at 16:00 Europe/Madrid", "profile.yml", "time: \"16:00\""),
    ("blog-publisher.md", "Slots, both at 16:00 Europe/Madrid", "profile.yml", "social: Europe/Madrid"),
    ("blog-publisher.md", "on the Europe/Madrid calendar", "profile.yml", "social: Europe/Madrid"),
    ("blog-publisher.md", "Extract 1: go-live day + 1 day", "profile.yml", "extract_1_days_after_go_live: 1"),
    ("blog-publisher.md", "the next Friday strictly after extract 1's date", "profile.yml", "extract_2_weekday: 5"),
    ("blog-publisher.md", "The URL is `https://www.benjis.com/images/blog/<slug>.jpg`", "profile.yml",
     "images_dir: public/images/blog"),
    ("blog-publisher.md", "Instagram rejects text-only posts", "profile.yml", "requires_image: true"),
    ("blog-publisher.md", "`pipeline/state/scheduled-social.json` in benjis-content-engine", "profile.yml",
     "dir: ~/dev/benjis-content-engine/pipeline/state"),
    ("blog-publisher.md", "Stock is never presented as Benji's work, sites or clients, and never used on case-study",
     "rules.md", "never used on case-study or portfolio pages"),
    ("blog-publisher.md", "`benjis-newwebsite/.claude/rules/blog-content.md` says \"never stock\"", "rules.md",
     "says \"never stock\""),
    ("blog-writer.md", "## Hard rules (from blog-content.md and the tone guide)", "agent",
     "## Hard rules (from the site rules, the tone guide and rules.md)"),
    ("blog-writer.md", "- Client names never in body copy", "rules.md",
     "Client names never in body copy; attribute by role and company type only."),
    ("blog-writer.md", "If no page fits, use `/contact` and say why", "profile.yml", "fallback_link: /contact"),
    ("blog-writer.md", "(and, if `/contact`, why)", "agent", "(and, if the fallback link, why)"),
    ("blog-publisher.md", "`node ~/.claude/skills/blog-seo-aeo/check.mjs <site-dir> <slug>`. Fix the post", "agent",
     "`node ~/.claude/skills/blog-seo-aeo/check.mjs <site-dir> <slug> --brand <brand> --ai-tells`. Fix the post"),
    ("blog-publisher.md", "(blog and Instagram); there is no no-hero publish", "agent",
     "(blog and any channel with `requires_image`); there is no no-hero publish"),
    ("blog-publisher.md", "Unsplash:", "agent", "Unsplash (only with `stock_policy: unsplash-fallback`):"),
    ("blog-publisher.md", "`check.mjs <site-dir> <slug> --base-url http://localhost:<port> --live`", "agent",
     "`check.mjs <site-dir> <slug> --brand <brand> --base-url http://localhost:<port> --live`"),
    ("blog-publisher.md", "the image file must exist at `public/images/blog/<slug>.jpg`", "profile.yml",
     "images_dir: public/images/blog"),
    ("blog-publisher.md", "There is no existing Buffer agent or integration in claude-agents as of 2026-11-23", "agent",
     "`content/engine/blog_social_scheduler.py --brand <brand>` implements this step"),
    ("blog-publisher.md", "Buffer status (not connected, not live yet, or not run)", "agent",
     "Buffer status (not connected, blocked, not live yet, or not run)"),
    # writer-publisher resolution: a failed claim or link check never goes to JP
    ("blog-publisher.md", "leave it failing and report it. Do not stuff keywords", "agent",
     "the failing claim goes through the writer-publisher resolution loop in Step 3, never to JP"),
    ("blog-publisher.md", "if a claim is unverified, do not merge, stop and report it", "agent",
     "An unverified claim goes through the resolution loop in Step 3 (writer rewrite, one round, then drop the sentence or skip the post), never to JP"),
    # no hold or report to JP for non-JP-only items: tells, hero, repeat photo, Phase B, skipping the row
    ("blog-writer.md", "JP can skip it on the page", "agent", "so the next run would pick it up again."),
    ("blog-publisher.md", "and ask JP once", "agent", "skip the post for the week (open no PR, schedule no social). Do not ask JP."),
    ("blog-publisher.md", "Report it to JP.", "agent", "take a fresh one from the same step, or the next step, as above."),
    ("blog-publisher.md", "is reported to JP and never patched in the post PR", "agent", "Do not report it to JP."),
    # #874: one insights queue per brand, so both queue calls carry the brand
    ("blog-writer.md", "with its trailing `/beat` removed. Never print", "agent",
     "put the brand from the run prompt in place of `<brand>` in both queue calls (`?brand=<brand>`)"),
    ("blog-writer.md", '"$BASE/insights/queue/next")"', "agent", '"$BASE/insights/queue/next?brand=<brand>")"'),
    ("blog-writer.md", '"$BASE/insights/queue/written"', "agent", '"$BASE/insights/queue/written?brand=<brand>"'),
]


class AgentProfileTests(unittest.TestCase):
    def test_agents_load_the_profile_at_the_top(self):  # AC 2.4
        for a in AGENTS:
            body = (REPO / "agents" / a).read_text().split("\n---\n", 1)[1]
            first_para = [p for p in body.split("\n\n") if p.strip() and not p.strip().startswith("#")][0]
            self.assertIn(TOP, first_para, a)

    def test_every_removed_line_is_inventoried(self):  # AC 2.3: nothing dropped silently
        n_branded = 0
        for a in AGENTS:
            now = (REPO / "agents" / a).read_text()
            removed = [l for l in (PRE / a).read_text().splitlines() if l.strip() and l not in now]
            for line in removed:
                n_branded += bool(BRAND_WORDS.search(line))
                hits = [i for i in INVENTORY if i[0] == a and i[1] in line]
                self.assertTrue(hits, f"{a}: removed line has no inventory row: {line[:120]}")
                if BRAND_WORDS.search(line):
                    self.assertTrue(any(h[2] != "agent" for h in hits),
                                    f"{a}: a removed brand line must move to the profile or rules.md: {line[:120]}")
        self.assertGreater(n_branded, 30)

    def test_inventory_rules_exist_in_their_new_home(self):
        files = {"profile.yml": (BRANDS / "benjis/profile.yml").read_text(),
                 "rules.md": (BRANDS / "benjis/rules.md").read_text()}
        for agent, old, where, needle in INVENTORY:
            now = (REPO / "agents" / agent).read_text()
            self.assertIn(old, (PRE / agent).read_text(), f"inventory phrase not in the pre-#873 {agent}: {old}")
            self.assertNotIn(old, now, f"still in {agent}: {old}")
            self.assertIn(needle, now if where == "agent" else files[where], f"{old!r} -> {where} should hold {needle!r}")

    def test_agents_reference_profile_fields(self):
        w = (REPO / "agents/blog-writer.md").read_text()
        p = (REPO / "agents/blog-publisher.md").read_text()
        for field in ("service_links", "cta.label", "tone_file", "seed_file", "site_rules_file", "timezones.post_date"):
            self.assertIn(field, w, field)
        for field in ("photos.drive_folder_id", "photos.stock_policy", "buffer.token_keychain", "buffer.slots",
                      "timezones.social", "domain", "alt_text.banned_words", "requires_image"):
            self.assertIn(field, p, field)



class LinkRuleTests(unittest.TestCase):
    """A failed link (404, 403/429 bot protection, a source or serviceLink that fails) never holds, never asks JP,
    never skips the post: one writer round, then the link is removed and the post publishes."""
    FILES = {"pub": REPO / "agents/blog-publisher.md", "writer": REPO / "agents/blog-writer.md",
             "weekly": REPO / "content/engine/prompts/weekly-run.md"}

    def read(self, key):
        return self.FILES[key].read_text()

    def test_publisher_removes_failed_links_and_publishes(self):
        pub = self.read("pub")
        for needle in ("A link that fails goes through the link rule in Step 3: it is removed, and the post still publishes.",
                       "- **Failed link** (any failing link, including HTTP 403 or 429 from bot protection",
                       "remove the link. Keep its sentence only if the sentence still reads correctly without the link; "
                       "otherwise drop the sentence. Then publish.",
                       "Never hold it, never ask JP.",
                       "A link never causes a skip.",
                       "it never holds the post and never goes to JP"):
            self.assertIn(needle, pub)

    def test_a_failed_link_is_never_a_skip_or_a_hold(self):
        pub, wr, wk = self.read("pub"), self.read("writer"), self.read("weekly")
        self.assertIn("never holds the post for a link", wr)
        self.assertIn("the publisher removes the link", wr)
        self.assertIn("a link never causes a skip", wk)
        self.assertIn("a link that still fails after the writer's round is removed while the post publishes", wk)
        self.assertIn("A sentence or link the publisher removes is not a hold", wk)
        for key, text in (("pub", pub), ("writer", wr), ("weekly", wk)):
            self.assertNotIn("the post does not publish", text, key)  # the old link-failure stop
            self.assertNotIn("drops the sentence.", text, key)  # the old writer line, now names the link
            self.assertNotIn("skip the post or drop", text, key)

    def test_403_from_bot_protection_is_a_failed_link(self):
        pub, wr, wk = self.read("pub"), self.read("writer"), self.read("weekly")
        self.assertIn("HTTP 403 or 429 from bot protection", pub)
        self.assertIn("403 or 429 to automation", wr)
        self.assertIn("403 from bot protection", wk)

    def test_writer_and_publisher_agree_on_one_round(self):
        self.assertIn("one revision round maximum", self.read("pub").lower())
        self.assertIn("one round only", self.read("writer").lower())
        self.assertIn("one revision round", self.read("weekly").lower())


class WriterOverrideTests(EngineCase):
    """writer_override in a profile routes the next N written posts to another writer agent, counted from the brand's
    run log, then falls back to blog-writer by itself."""
    SPECIALIST = "green-building-plants-writer"
    RUNLOG = "dev/benjis-content-engine/pipeline/state/daily-autopublish-log.jsonl"

    def setUp(self):
        super().setUp()
        self.dir = self.profiles({"benjis": {"writer_override": {"agent": self.SPECIALIST, "posts": 4,
                                                                  "since": "2026-12-11"}}})

    def written(self, n, brand="benjis", date="2026-12-15", result="pr_opened"):
        return [{"date": date, "brand": brand, "run": "daily", "slug": f"post-{i}", "result": result}
                for i in range(n)]

    def writer(self, rows, brand="benjis"):
        self.write_jsonl(self.home / self.RUNLOG, rows)
        r = self.run_cmd(["python3", "-I", ENGINE / "profile.py", brand, "--writer"], CONTENT_PROFILES_DIR=self.dir)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.split()

    def test_four_runs_pick_the_specialist_then_it_falls_back(self):
        for n, left in ((0, 4), (1, 3), (2, 2), (3, 1)):
            self.assertEqual(self.writer(self.written(n)), [self.SPECIALIST, str(left)], f"after {n} posts")
        self.assertEqual(self.writer(self.written(4)), ["blog-writer", "0"])
        self.assertEqual(self.writer(self.written(6)), ["blog-writer", "0"])

    def test_no_run_log_means_the_whole_override_is_left(self):
        r = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis", "--writer"], CONTENT_PROFILES_DIR=self.dir)
        self.assertEqual(r.stdout.split(), [self.SPECIALIST, "4"])

    def test_only_written_posts_of_this_brand_since_the_start_date_count(self):
        rows = (self.written(4, brand="field-services") + self.written(4, date="2026-12-08")
                + self.written(4, result="skipped") + self.written(4, result="no approved topic")
                + [{"date": "2026-12-15", "brand": "benjis", "run": "publish", "slug": "x", "result": "published"}]
                + [{"date": "2026-12-15", "brand": "benjis", "run": "daily", "result": "pr_opened"}])
        self.assertEqual(self.writer(rows), [self.SPECIALIST, "4"])
        self.assertEqual(self.writer(rows + self.written(1, result="held")), [self.SPECIALIST, "3"])
        on_start = self.written(1, date="2026-12-11") + self.written(1, date="2026-12-10")
        self.assertEqual(self.writer(on_start), [self.SPECIALIST, "3"])  # since is inclusive

    def test_zero_posts_means_blog_writer(self):
        d = self.profiles({"benjis": {"writer_override": {"agent": self.SPECIALIST, "posts": 0, "since": "2026-12-11"}}})
        r = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis", "--writer"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.stdout.split(), ["blog-writer", "0"])

    def test_a_profile_without_override_uses_blog_writer(self):
        self.assertEqual(self.writer([], brand="field-services"), ["blog-writer", "0"])

    def test_wrapper_shell_and_rendered_prompt_name_the_chosen_writer(self):
        prompt = ENGINE / "prompts/weekly-run.md"
        for n, agent in ((3, self.SPECIALIST), (4, "blog-writer")):
            self.write_jsonl(self.home / self.RUNLOG, self.written(n))
            sh = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis", "--shell"], CONTENT_PROFILES_DIR=self.dir)
            self.assertIn(f"P_WRITER={agent}\n", sh.stdout)
            out = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis", "--render", prompt],
                               CONTENT_PROFILES_DIR=self.dir).stdout
            self.assertIn(f"Run the {agent} agent (definition: {REPO}/agents/{agent}.md)", out)
            self.assertIn(f"run the same writer ({agent}) once in revision mode", out)
            self.assertIn(f'"writer":"{agent}"', out)
            self.assertIn('"missing_knowledge"', out)

    def test_unknown_agent_or_bad_fields_are_rejected(self):
        for bad in ({"agent": "Not A Name.md", "posts": 4, "since": "2026-12-11"},
                    {"agent": self.SPECIALIST, "posts": -1, "since": "2026-12-11"},
                    {"agent": self.SPECIALIST, "posts": 4, "since": "soon"}):
            d = self.profiles({"benjis": {"writer_override": bad}})
            r = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis"], CONTENT_PROFILES_DIR=d)
            self.assertEqual(r.returncode, 2, bad)
            self.assertIn("writer_override", r.stderr)

    def test_benjis_profile_routes_the_next_four_posts(self):
        import yaml
        wo = yaml.safe_load((BRANDS / "benjis/profile.yml").read_text())["writer_override"]
        self.assertEqual((wo["agent"], wo["posts"]), (self.SPECIALIST, 4))
        self.assertTrue((REPO / "agents" / f"{wo['agent']}.md").is_file())


class GreenBuildingWriterAgentTests(unittest.TestCase):
    def front(self, name):
        import yaml
        text = (REPO / "agents" / name).read_text()
        return yaml.safe_load(text.split("---\n", 2)[1]), text

    def test_same_tools_model_and_effort_as_blog_writer(self):
        new, _ = self.front("green-building-plants-writer.md")
        old, _ = self.front("blog-writer.md")
        self.assertEqual(new["name"], "green-building-plants-writer")
        for k in ("tools", "model", "effort"):
            self.assertEqual(new[k], old[k], k)

    def test_reads_its_knowledge_base_and_keeps_the_writer_contract(self):
        _, text = self.front("green-building-plants-writer.md")
        for needle in ("content/knowledge/green-building-plants/", "skills/green-building-plants-writing/SKILL.md",
                       "Missing knowledge:", "blog/<slug>", "agents/blog-publisher.md", TOP,
                       '"$BASE/insights/queue/next?brand=<brand>")"', "insights/queue/written?brand=<brand>",
                       "`Check:` / `Sentence:` / `Reason:`", "One round only", "never publish"):
            self.assertIn(needle, text)
        self.assertNotIn("\u2014", text)


if __name__ == "__main__":
    unittest.main()
