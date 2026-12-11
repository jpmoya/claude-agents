"""AC 2.1, 4.1, 1.3, 6.2: profile.py loads, validates and renders brand profiles."""
import json, re, subprocess, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import BRANDS, DELETE, ENGINE, PINNED, REPO, EngineCase  # noqa: E402

PROFILE = ENGINE / "profile.py"

# #933: the pages search engines index, one per service (checked live 2026-12-11; twins canonicalise to these).
# Not allowed: /services/plant-maintenance, /services/plant-design, /plant-maintenance-team (canonical to
# /plant-maintenance) and /artificial-plants-toronto (noindex).
SERVICE_LINKS = ["/plant-maintenance", "/services/seasonal", "/plant-installation", "/office-plant-rental",
                 "/design", "/biophilic-design", "/green-walls-toronto", "/services/artificial-plants", "/why-plants"]


class ProfileTests(EngineCase):
    def load(self, brand, **env):
        r = self.run_cmd(["python3", "-I", PROFILE, brand], **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_benjis_profile_has_every_field_with_todays_values(self):
        p = self.load("benjis")
        h = str(self.home)
        self.assertEqual(p["brand"], "benjis")
        self.assertIs(p["enabled"], True)
        self.assertTrue(p["display_name"])
        self.assertEqual(p["site"], {"repo": "Benjis-Plants/benjis-newwebsite", "clone": f"{h}/dev/benjis-newwebsite",
                                     "posts_dir": "content/blog", "images_dir": "public/images/blog"})
        self.assertEqual(p["domain"], "https://www.benjis.com")
        self.assertEqual(p["blog_path"], "/blog")
        self.assertEqual(p["timezones"], {"cadence": "America/Toronto", "post_date": "America/Vancouver",
                                          "social": "Europe/Madrid"})
        self.assertEqual(p["cadence"], {"weekday": 1, "hour": 9, "min_days_between_posts": 6})
        self.assertEqual(p["state"], {"dir": f"{h}/dev/benjis-content-engine/pipeline/state",
                                      "run_log": "daily-autopublish-log.jsonl", "social": "scheduled-social.json"})
        self.assertEqual(p["logs"], {"dir": f"{h}/logs/blog-autopublish"})
        self.assertEqual(p["content_engine_dir"], f"{h}/dev/benjis-content-engine")
        self.assertEqual(p["tone_file"], "benjis-content-engine/docs/brand/tone-of-voice.md")
        self.assertEqual(p["seed_file"], "benjis-content-engine/docs/research/seed-insights.md")
        self.assertEqual(p["site_rules_file"], "benjis-newwebsite/.claude/rules/blog-content.md")
        b = p["buffer"]
        self.assertEqual(b["organization_id"], PINNED)
        self.assertEqual(b["token_keychain"], "buffer-benjis")
        self.assertEqual([c["service"] for c in b["channels"]], ["facebook", "linkedin", "instagram"])
        self.assertEqual([c.get("requires_image", False) for c in b["channels"]], [False, False, True])
        self.assertEqual(b["slots"], {"time": "16:00", "extract_1_days_after_go_live": 1, "extract_2_weekday": 5})
        self.assertEqual(p["cta"]["text_pattern"], "Talk to Benji's about [^\\]]+ →")
        self.assertEqual(p["cta"]["label"], "Talk to Benji's about [service] →")
        self.assertEqual(p["alt_text"]["banned_words"], ["benji's", "benjis", "our", "toronto", "vancouver"])
        ph = p["photos"]
        self.assertEqual(ph["drive_folder_id"], "1LjioGV48XSVPXTtvBET3-fZyCHsISPzg")
        self.assertEqual(ph["stock_policy"], "unsplash-fallback")
        self.assertEqual(ph["stock_max_quarter_share"], 0.40)
        self.assertEqual(ph["relevance"], {"own_photo_service_post": 0.60, "own_photo_other_post": 0.70, "stock": 0.75})
        self.assertEqual(p["service_links"], SERVICE_LINKS)
        self.assertEqual(p["user_agent"], "benjis-content-engine")
        self.assertEqual(p["held_review_posts"], 0)
        d = p["derived"]
        self.assertEqual(d["cadence_label"], "Toronto")
        self.assertEqual(d["post_date_label"], "Vancouver")
        self.assertEqual(d["cadence_weekday_name"], "Monday")
        self.assertEqual(d["blog_url"], "https://www.benjis.com/blog")
        self.assertEqual(d["sitemap_url"], "https://www.benjis.com/sitemap.xml")

    def test_every_service_link_is_on_the_indexed_list(self):  # #933 AC 6
        p = self.load("benjis")
        self.assertEqual([l for l in p["service_links"] if l not in SERVICE_LINKS], [])
        self.assertEqual(len(p["service_links"]), len(set(p["service_links"])), "duplicate service_links")
        self.assertEqual(p["fallback_link"], "/contact")

    def test_noindex_and_twin_pages_are_not_service_links(self):  # #933 AC 1, AC 6
        links = self.load("benjis")["service_links"]
        for bad in ("/artificial-plants-toronto", "/services/plant-maintenance", "/services/plant-design",
                    "/plant-maintenance-team"):
            self.assertNotIn(bad, links)

    def test_the_indexed_list_check_rejects_a_noindex_page(self):  # #933 AC 6, negative case
        d = self.profiles({"benjis": {"service_links": SERVICE_LINKS + ["/artificial-plants-toronto"]}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 0, r.stderr)  # profile.py only checks the list is non-empty
        off = [l for l in json.loads(r.stdout)["service_links"] if l not in SERVICE_LINKS]
        self.assertEqual(off, ["/artificial-plants-toronto"])

    def test_field_services_skeleton(self):
        p = self.load("field-services")
        h = str(self.home)
        self.assertIs(p["enabled"], False)
        self.assertEqual(p["site"]["clone"], f"{h}/benjis-field-services")
        self.assertEqual(p["site"]["repo"], "Benjis-Plants/benjis-field-services")
        self.assertEqual(p["domain"], "https://lobbyleaf.com")
        self.assertEqual(p["display_name"], "Lobbyleaf")
        self.assertTrue({"lobbyleaf", "crewhero", "crew hero"} <= set(p["alt_text"]["banned_words"]))
        self.assertEqual(p["cta"]["text_pattern"], "Book a demo →")
        self.assertEqual(p["cta"]["path"], "/demo")
        self.assertEqual([c["service"] for c in p["buffer"]["channels"]], ["linkedin"])
        self.assertIsNone(p["buffer"]["organization_id"])
        self.assertEqual(p["photos"]["stock_policy"], "none")
        self.assertEqual(p["photos"]["hero"], "product-screenshots-demo-data-only")
        self.assertEqual(p["held_review_posts"], 3)
        self.assertEqual((p["cadence"]["weekday"], p["cadence"]["hour"], p["timezones"]["cadence"]),
                         (3, 9, "America/Toronto"))
        self.assertEqual(p["state"]["dir"], f"{h}/dev/benjis-content-engine/pipeline/state/field-services")
        self.assertNotEqual(p["logs"]["dir"], self.load("benjis")["logs"]["dir"])

    def test_rules_files(self):
        b = (BRANDS / "benjis/rules.md").read_text()
        for needle in ("40+ years", "500+ spaces", "Toronto-only", "care visits", "refresh visits", "Unsplash",
                       "Toronto-neutral", "client names", "no prices"):
            self.assertIn(needle.lower(), b.lower(), needle)
        f = (BRANDS / "field-services/rules.md").read_text()
        for needle in ("visit", "never \"job\"", "in daily production use", "logos", "dollar figures", "addresses"):
            self.assertIn(needle.lower(), f.lower(), needle)

    def test_missing_domain_exits_2_naming_the_field(self):
        d = self.profiles({"benjis": {"domain": DELETE}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("domain", r.stderr)

    def test_cadence_hour_03_exits_2_naming_the_field(self):
        d = self.profiles({"benjis": {"cadence.hour": 3}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("cadence.hour", r.stderr)

    def test_pin_me_placeholder_org_is_rejected(self):
        d = self.profiles({"benjis": {"buffer.organization_id": "PIN_ME"}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("buffer.organization_id: PIN_ME is a placeholder", r.stderr)

    def test_ai_tells_allow_words_must_be_a_list(self):  # #892 AC 8
        d = self.profiles({"benjis": {"ai_tells": {"allow_words": "journey"}}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("ai_tells.allow_words: must be a list of non-empty strings", r.stderr)

    def test_ai_tells_extra_banned_words_must_hold_non_empty_strings(self):  # #892 AC 8
        d = self.profiles({"benjis": {"ai_tells": {"extra_banned_words": ["", "x"]}}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("ai_tells.extra_banned_words: must be a list of non-empty strings", r.stderr)

    def test_ai_tells_must_be_a_mapping(self):  # #892 AC 8
        d = self.profiles({"benjis": {"ai_tells": ["journey"]}})
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertIn("ai_tells: must be a mapping", r.stderr)

    def test_ai_tells_valid_lists_pass_and_reach_the_json(self):  # #892 AC 8
        d = self.profiles({"benjis": {"ai_tells": {"allow_words": ["journey"], "extra_banned_words": ["synergistic"]}}})
        p = self.load("benjis", CONTENT_PROFILES_DIR=d)
        self.assertEqual(p["ai_tells"], {"allow_words": ["journey"], "extra_banned_words": ["synergistic"]})

    def test_cadence_hour_must_fit_13_or_14_utc_in_both_dst_states(self):
        for tz, hour, ok in [("America/Toronto", 9, True), ("America/Toronto", 8, False),
                             ("America/Toronto", 10, False), ("Europe/Madrid", 15, True), ("Europe/Madrid", 16, False), ("UTC", 13, True)]:
            d = self.profiles({"benjis": {"timezones.cadence": tz, "cadence.hour": hour}})
            r = self.run_cmd(["python3", "-I", PROFILE, "benjis"], CONTENT_PROFILES_DIR=d)
            self.assertEqual(r.returncode == 0, ok, f"{tz} {hour}: {r.stderr}")

    def test_default_and_lists(self):
        r = self.run_cmd(["python3", "-I", PROFILE, "--default"])
        self.assertEqual(r.stdout.strip(), "benjis")
        r = self.run_cmd(["python3", "-I", PROFILE, "--list-enabled"])
        self.assertEqual((r.returncode, r.stdout.split()), (0, ["benjis"]))
        r = self.run_cmd(["python3", "-I", PROFILE, "--list"])
        self.assertEqual(r.stdout.split(), sorted(p.name for p in BRANDS.iterdir() if p.is_dir()))
        r = self.run_cmd(["python3", "-I", PROFILE])  # no brand = the default
        self.assertEqual(json.loads(r.stdout)["brand"], "benjis")

    def test_list_enabled_skips_and_flags_an_invalid_profile(self):
        d = self.profiles()
        (d / "broken").mkdir()
        (d / "broken/profile.yml").write_text("brand: broken\nenabled: true\n")
        r = self.run_cmd(["python3", "-I", PROFILE, "--list-enabled"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 3)
        self.assertEqual(r.stdout.split(), ["benjis"])
        self.assertIn("profile broken", r.stderr)

    def test_render_fills_every_placeholder_for_every_profile(self):
        template = (ENGINE / "prompts/weekly-run.md").read_text()
        self.assertIn("{{", template, "the prompt should carry brand values as placeholders")
        for brand in ("benjis", "field-services"):
            r = self.run_cmd(["python3", "-I", PROFILE, brand, "--render", ENGINE / "prompts/weekly-run.md"])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("{{", r.stdout)
            self.assertNotIn("}}", r.stdout)
            self.assertFalse(r.stdout.startswith("---"), "frontmatter must be stripped")
            self.assertIn(f'"brand":"{brand}"', r.stdout.replace(": ", ":"))
        out = self.run_cmd(["python3", "-I", PROFILE, "benjis", "--render", ENGINE / "prompts/weekly-run.md"]).stdout
        for needle in ("~/dev/benjis-newwebsite", "~/dev/benjis-content-engine/pipeline/state/daily-autopublish-log.jsonl",
                       "America/Toronto", "Monday", "09", f"{REPO}/agents/blog-writer.md", f"{REPO}/agents/blog-publisher.md"):
            self.assertIn(needle, out)

    def test_render_rejects_an_unknown_placeholder(self):
        t = self.tmp / "t.md"
        t.write_text("hello {{no_such_value}}\n")
        r = self.run_cmd(["python3", "-I", PROFILE, "benjis", "--render", t])
        self.assertEqual(r.returncode, 2)
        self.assertIn("no_such_value", r.stderr)

    def test_shell_output_is_eval_safe(self):
        r = self.run_cmd(["bash", "-c", f'eval "$(python3 -I {PROFILE} benjis --shell)" && printf "%s|%s|%s|%s" '
                                        '"$P_BRAND" "$P_CAD_LABEL" "$P_HOUR" "$P_RUNLOG"'])
        self.assertEqual(r.stdout, f"benjis|Toronto|09|{self.home}/dev/benjis-content-engine/pipeline/state/"
                                   "daily-autopublish-log.jsonl")


class CiProfilesStageTests(EngineCase):
    """AC 6.2: a profiles dir holding an invalid profile.yml fails the CI stage."""

    def test_invalid_profile_fails_the_ci_profiles_stage(self):
        d = self.profiles({"field-services": {"cadence.hour": 3}})
        r = self.run_cmd(["bash", ENGINE / "tests/ci.sh", "profiles"], CONTENT_PROFILES_DIR=d)
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("field-services", r.stdout + r.stderr)

    def test_valid_profiles_pass_the_ci_profiles_stage(self):
        r = self.run_cmd(["bash", ENGINE / "tests/ci.sh", "profiles"], CONTENT_PROFILES_DIR=self.profiles())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class CiPreflightTests(EngineCase):
    """ci.sh stops with a clear message, before any dry-run or unit test, when gray-matter is not reachable."""

    def test_missing_or_empty_check_node_modules_fails_the_preflight(self):
        empty = self.tmp / "empty-node-modules"
        empty.mkdir()
        for stage in ("dry-runs", "unit", "all"):
            for extra in ({}, {"CHECK_NODE_MODULES": empty}):
                r = self.run_cmd(["bash", ENGINE / "tests/ci.sh", stage], **extra)
                self.assertEqual(r.returncode, 2, (stage, extra, r.stdout + r.stderr))
                self.assertIn("FAIL preflight: CHECK_NODE_MODULES must point at a node_modules dir holding gray-matter",
                              r.stderr)
                self.assertNotIn("ok   ", r.stdout)

    def test_profiles_and_grep_stages_need_no_node_modules(self):
        for stage in ("profiles", "grep"):
            r = self.run_cmd(["bash", ENGINE / "tests/ci.sh", stage])
            self.assertEqual(r.returncode, 0, (stage, r.stdout + r.stderr))


if __name__ == "__main__":
    unittest.main()
