"""run-blog.sh, run-social.sh, run-all.sh: disabled profiles, per-brand gate and run log, held review, brand keys."""
import json, os, shutil, stat, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import ENGINE, REPO, EngineCase  # noqa: E402

RUN_BLOG = ENGINE / "run-blog.sh"
BENJIS_LOG = "dev/benjis-content-engine/pipeline/state/daily-autopublish-log.jsonl"
FS_LOG = "dev/benjis-content-engine/pipeline/state/field-services/daily-autopublish-log.jsonl"


def stub(path, body):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


def daily(date, brand=None, **kw):
    row = {"date": date, "run": "daily"}
    if brand:
        row["brand"] = brand
    row.update(kw)
    return row


def pr_opened(date, brand=None, slug="a-post", pr=7):
    return daily(date, brand, queue_id="q1", slug=slug, pr_url=f"https://github.com/o/site/pull/{pr}", live_url=None,
                 buffer="scheduler runs after merge", holds=[], result="pr_opened")


def published(date, brand=None):
    row = {"date": date, "run": "publish", "slug": f"p-{date}", "result": "published", "merge_exit": 0}
    if brand:
        row["brand"] = brand
    return row


class WrapperCase(EngineCase):
    def setUp(self):
        super().setUp()
        self.site_repo("dev/benjis-newwebsite", {"old-post": "2026-10-01"})
        self.site_repo("benjis-field-services", {"fs-old-post": "2026-10-01"})

    def blog(self, *args, **env):
        return self.run_cmd([RUN_BLOG, *args], **env)


class InsightQueueRefreshTests(WrapperCase):
    """Every engine run refreshes the status page's insight queue before the gate: the weekly run calls the push
    with --all-ranked, even on a day the gate closes, and a failing push never stops the run."""

    def setUp(self):
        super().setUp()
        self.engine = self.tmp / "engine"
        shutil.copytree(ENGINE, self.engine, ignore=shutil.ignore_patterns("tests", "__pycache__"))
        self.calls = self.tmp / "calls"
        self.push = stub(self.tmp / "bin/push", f'echo "PUSH $*" >> "{self.calls}"; exit ${{PUSH_EXIT:-0}}')
        self.claude = stub(self.tmp / "bin/claude", f'echo CLAUDE >> "{self.calls}"')

    def run_blog(self, now, push_exit=0):
        r = self.run_cmd([self.engine / "run-blog.sh", "--brand", "benjis"], CLAUDE_BIN=self.claude, BLOG_GATE_NOW=now,
                         BLOG_ALLOW_CLOCK_OVERRIDE=1, CONTENT_PROFILES_DIR=self.profiles(), INSIGHT_PUSH_BIN=self.push,
                         PUSH_EXIT=push_exit)
        lines = self.calls.read_text().splitlines() if self.calls.exists() else []
        return r, lines

    def test_open_gate_pushes_all_ranked_before_claude(self):
        r, lines = self.run_blog("2026-11-30 09:10")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(lines, ["PUSH --all-ranked --brand benjis", "CLAUDE"])

    def test_closed_gate_still_refreshes_the_queue_and_skips_claude(self):
        r, lines = self.run_blog("2026-12-01 09:10")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(lines, ["PUSH --all-ranked --brand benjis"])

    def test_failed_push_is_reported_and_the_run_goes_on(self):
        r, lines = self.run_blog("2026-11-30 09:10", push_exit=1)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(lines, ["PUSH --all-ranked --brand benjis", "CLAUDE"])
        routes = [e.get("event", {}).get("tags", {}).get("route") for e in self.events()]
        self.assertIn("run-blog.sh", routes)

    def test_dry_run_does_not_push(self):
        r = self.run_cmd([self.engine / "run-blog.sh", "--brand", "benjis", "--dry-run"], INSIGHT_PUSH_BIN=self.push,
                         BLOG_GATE_NOW="2026-11-30 09:10", CONTENT_PROFILES_DIR=self.profiles())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(self.calls.exists())


class DisabledProfileTests(WrapperCase):
    def test_non_dry_disabled_profile_exits_0_without_starting_claude(self):
        marker = self.tmp / "claude-called"
        claude = stub(self.tmp / "bin/claude", f'touch "{marker}"')
        r = self.blog("--brand", "field-services", CLAUDE_BIN=claude)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "profile field-services disabled")
        self.assertFalse(marker.exists())

    def test_dry_run_runs_a_disabled_profile_and_says_so_first(self):
        r = self.blog("--dry-run", "--brand", "field-services", BLOG_GATE_NOW="2026-12-02 09:10")
        lines = r.stdout.splitlines()
        self.assertEqual(lines[0], "profile field-services disabled: cron skips it")
        self.assertTrue(any(l.startswith("gate OPEN (2026-12-02 09:xx Toronto, Wednesday") for l in lines), r.stdout)

    def test_enabled_profile_has_no_disabled_line(self):
        r = self.blog("--dry-run", "--brand", "benjis", BLOG_GATE_NOW="2026-11-30 09:10")
        self.assertNotIn("disabled", r.stdout)

    def test_no_brand_is_the_default_brand(self):
        a = self.blog("--dry-run", BLOG_GATE_NOW="2026-11-30 09:10").stdout
        b = self.blog("--dry-run", "--brand", "benjis", BLOG_GATE_NOW="2026-11-30 09:10").stdout
        self.assertEqual(a, b)
        self.assertIn("gate OPEN", a)

    def test_invalid_profile_fails_and_is_reported(self):
        d = self.profiles({"benjis": {"cadence.hour": 3}})
        r = self.blog("--dry-run", "--brand", "benjis", CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        self.assertEqual([e["event"]["tags"]["route"] for e in self.events()], ["profile.py"])

    def test_works_through_a_symlink_with_the_old_name(self):
        link = self.home / "scripts/run-daily-blog.sh"
        link.parent.mkdir()
        link.symlink_to(RUN_BLOG)
        r = self.run_cmd([link, "--dry-run"], BLOG_GATE_NOW="2026-11-30 09:10")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("gate OPEN (2026-11-30 09:xx Toronto, Monday", r.stdout)


class SharedRunLogTests(WrapperCase):
    """AC 3.2/3.3: both brands in ONE run log file (field-services' state.dir pointed at benjis')."""

    def setUp(self):
        super().setUp()
        self.d = self.profiles({"field-services": {"state.dir": "~/dev/benjis-content-engine/pipeline/state"}})
        self.log = self.home / BENJIS_LOG

    def gate(self, brand, now):
        return self.blog("--dry-run", "--brand", brand, BLOG_GATE_NOW=now, CONTENT_PROFILES_DIR=self.d).stdout

    def test_other_brand_published_yesterday_keeps_the_gate_open(self):
        self.write_jsonl(self.log, [published("2026-11-29", "field-services")])
        self.assertIn("gate OPEN", self.gate("benjis", "2026-11-30 09:10"))
        self.write_jsonl(self.log, [published("2026-12-01", "benjis")])
        self.assertIn("gate OPEN", self.gate("field-services", "2026-12-02 09:10"))

    def test_same_brand_published_yesterday_closes_the_gate(self):
        self.write_jsonl(self.log, [published("2026-11-29", "benjis")])
        self.assertIn("gate closed: a post was published on 2026-11-29", self.gate("benjis", "2026-11-30 09:10"))
        self.write_jsonl(self.log, [published("2026-12-01", "field-services")])
        self.assertIn("gate closed: a post was published on 2026-12-01", self.gate("field-services", "2026-12-02 09:10"))

    def test_legacy_lines_without_brand_count_as_the_default_brand(self):
        self.write_jsonl(self.log, [published("2026-11-29")])
        self.assertIn("gate closed: a post was published", self.gate("benjis", "2026-11-30 09:10"))
        self.write_jsonl(self.log, [published("2026-12-01")])
        self.assertIn("gate OPEN", self.gate("field-services", "2026-12-02 09:10"))

    def test_already_ran_is_per_brand(self):
        self.write_jsonl(self.log, [daily("2026-11-30", "field-services")])
        self.assertIn("gate OPEN", self.gate("benjis", "2026-11-30 09:10"))
        self.write_jsonl(self.log, [daily("2026-11-30")])  # legacy line = benjis
        self.assertIn("gate closed: already ran on 2026-11-30", self.gate("benjis", "2026-11-30 09:10"))
        self.write_jsonl(self.log, [daily("2026-12-02")])
        self.assertIn("gate OPEN", self.gate("field-services", "2026-12-02 09:10"))

    def test_post_phase_reads_only_this_brands_daily_line(self):
        runlog = self.write_jsonl(self.tmp / "dry.jsonl", [pr_opened("2026-11-30", "field-services")])
        out = self.blog("--dry-run", "--brand", "benjis", BLOG_GATE_NOW="2026-11-30 09:10", BLOG_DRY_RUNLOG=runlog,
                        CONTENT_PROFILES_DIR=self.d).stdout
        self.assertIn("post phase: SKIP no daily log line for today (nothing merged)", out)


class HeldReviewTests(WrapperCase):
    """AC 4.4: held_review_posts: N holds the first N posts of the brand."""

    def post_phase(self, published_lines, **env):
        self.write_jsonl(self.home / FS_LOG, published_lines)
        runlog = self.write_jsonl(self.tmp / "dry.jsonl", [pr_opened("2026-12-02", "field-services")])
        return self.blog("--dry-run", "--brand", "field-services", BLOG_GATE_NOW="2026-12-02 09:10",
                         BLOG_DRY_RUNLOG=runlog, **env).stdout

    def test_first_three_posts_are_held(self):
        out = self.post_phase([published("2026-11-01", "field-services"), published("2026-11-10", "field-services")])
        self.assertIn("post phase: SKIP first 3 posts held for JP review (nothing merged)", out)

    def test_after_three_published_posts_it_merges(self):
        pr = self.tmp / "pr.json"
        pr.write_text(json.dumps({"number": 7, "state": "OPEN", "isDraft": False, "baseRefName": "main",
                                  "headRefName": "blog/a-post", "headRefOid": "abcdef1234567890", "mergeable": "MERGEABLE",
                                  "files": [{"path": "content/blog/a-post.mdx"}], "filesAdded": ["content/blog/a-post.mdx"],
                                  "statusCheckRollup": [{"name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS"}]}))
        out = self.post_phase([published(d, "field-services") for d in ("2026-10-01", "2026-10-08", "2026-10-15")],
                              BLOGMERGE_PR_FILE=pr, BLOGMERGE_HTTP_FILE=self.write_jsonl(self.tmp / "h.json", []))
        self.assertNotIn("held for JP review", out)
        self.assertIn("WOULD MERGE #7", out)
        self.assertIn("https://lobbyleaf.com/blog/a-post", out)

    def test_benjis_published_lines_do_not_count_for_field_services(self):
        d = self.profiles({"field-services": {"state.dir": "~/dev/benjis-content-engine/pipeline/state"}})
        self.write_jsonl(self.home / BENJIS_LOG, [published(x) for x in ("2026-10-01", "2026-10-08", "2026-10-15")])
        runlog = self.write_jsonl(self.tmp / "dry.jsonl", [pr_opened("2026-12-02", "field-services")])
        out = self.blog("--dry-run", "--brand", "field-services", BLOG_GATE_NOW="2026-12-02 09:10",
                        BLOG_DRY_RUNLOG=runlog, CONTENT_PROFILES_DIR=d).stdout
        self.assertIn("first 3 posts held for JP review", out)


class LiveRunTests(WrapperCase):
    """AC 3.1: lines the wrapper writes carry "brand" (non-dry, claude/merge/social stubbed in a copied engine)."""

    def setUp(self):
        super().setUp()
        self.engine = self.tmp / "engine"
        shutil.copytree(ENGINE, self.engine, ignore=shutil.ignore_patterns("tests", "__pycache__"))
        (self.engine / "blog_merge_and_verify.py").write_text("import sys\nprint('merge stub', *sys.argv[1:])\n")
        stub(self.engine / "run-social.sh", f'echo "$*" >> "{self.tmp}/social-calls"')

    def run_live(self, brand, now, profiles, line):
        log = self.home / (BENJIS_LOG if brand == "benjis" else FS_LOG)
        claude = stub(self.tmp / "bin/claude", f"echo '{json.dumps(line)}' >> \"{log}\"; echo \"$PWD\" > \"{self.tmp}/cwd\"")
        r = self.run_cmd([self.engine / "run-blog.sh", "--brand", brand], CLAUDE_BIN=claude, BLOG_GATE_NOW=now,
                         BLOG_ALLOW_CLOCK_OVERRIDE=1, CONTENT_PROFILES_DIR=profiles)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return [json.loads(l) for l in log.read_text().splitlines()]

    def test_publish_line_carries_brand(self):
        (self.home / "dev/benjis-content-engine").mkdir(parents=True, exist_ok=True)
        rows = self.run_live("benjis", "2026-11-30 09:10", self.profiles(), pr_opened("2026-11-30", "benjis"))
        self.assertEqual(rows[-1]["run"], "publish")
        self.assertEqual(rows[-1]["brand"], "benjis")
        self.assertEqual(rows[-1]["result"], "published")
        self.assertEqual(rows[-1]["live_url"], "https://www.benjis.com/blog/a-post")
        self.assertEqual((self.tmp / "social-calls").read_text().split(), ["--brand", "benjis", "--no-gate"])
        self.assertEqual((self.tmp / "cwd").read_text().strip(), str(self.home / "dev/benjis-content-engine"))

    def test_held_line_carries_brand(self):
        d = self.profiles({"field-services": {"enabled": True}})
        (self.home / "dev/benjis-content-engine").mkdir(parents=True, exist_ok=True)
        rows = self.run_live("field-services", "2026-12-02 09:10", d, pr_opened("2026-12-02", "field-services"))
        self.assertEqual(rows[-1]["brand"], "field-services")
        self.assertEqual(rows[-1]["result"], "held")
        self.assertEqual(rows[-1]["holds"], ["first 3 posts held for JP review"])
        self.assertFalse((self.tmp / "social-calls").exists())

    def test_claude_failure_is_reported(self):
        (self.home / "dev/benjis-content-engine").mkdir(parents=True, exist_ok=True)
        claude = stub(self.tmp / "bin/claude", "exit 4")
        self.run_cmd([self.engine / "run-blog.sh"], CLAUDE_BIN=claude, BLOG_GATE_NOW="2026-11-30 09:10",
                     BLOG_ALLOW_CLOCK_OVERRIDE=1, CONTENT_PROFILES_DIR=self.profiles())
        tags = [e["event"]["tags"] for e in self.events()]
        self.assertIn({"route": "run-blog.sh", "brand": "benjis"},
                      [{k: t[k] for k in ("route", "brand")} for t in tags])

    def test_clock_override_is_ignored_without_the_test_flag(self):
        claude = stub(self.tmp / "bin/claude", "true")
        self.run_cmd([self.engine / "run-blog.sh"], CLAUDE_BIN=claude, BLOG_GATE_NOW="2026-12-01 09:10",
                     CONTENT_PROFILES_DIR=self.profiles())
        log = (self.home / "logs/blog-autopublish/cron.log").read_text()
        self.assertNotIn("2026-12-01", log, "a non-dry run must use the real clock")


class RunAllTests(EngineCase):
    """AC 4.2: run-all.sh runs every ENABLED profile, in sequence."""

    def setUp(self):
        super().setUp()
        self.engine = self.tmp / "content/engine"
        self.engine.mkdir(parents=True)
        for f in ("run-all.sh", "profile.py", "report_error.py", "blog_social_scheduler.py"):
            shutil.copy2(ENGINE / f, self.engine / f)
        self.calls = self.tmp / "calls"
        for name in ("run-blog.sh", "run-social.sh"):
            stub(self.engine / name, f'echo "{name} $*" >> "{self.calls}"; [ "$2" != "${{FAIL_BRAND:-}}" ]')
        shutil.copytree(ENGINE.parent / "brands", self.tmp / "content/brands")
        self.brands = self.tmp / "content/brands"

    def calls_made(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_weekly_runs_only_enabled_profiles(self):
        r = self.run_cmd([self.engine / "run-all.sh", "weekly"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.calls_made(), ["run-blog.sh --brand benjis"])

    def test_social_runs_only_enabled_profiles(self):
        self.run_cmd([self.engine / "run-all.sh", "social"])
        self.assertEqual(self.calls_made(), ["run-social.sh --brand benjis"])

    def test_two_enabled_profiles_run_in_sequence_and_a_failure_does_not_stop_the_next(self):
        f = self.brands / "field-services/profile.yml"
        f.write_text(f.read_text().replace("enabled: false", "enabled: true"))
        r = self.run_cmd([self.engine / "run-all.sh", "weekly"], FAIL_BRAND="benjis")
        self.assertEqual(self.calls_made(), ["run-blog.sh --brand benjis", "run-blog.sh --brand field-services"])
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual([(e["event"]["tags"]["route"], e["event"]["tags"]["brand"]) for e in self.events()],
                         [("run-all.sh", "benjis")])

    def test_an_invalid_profile_does_not_stop_valid_ones(self):
        (self.brands / "broken").mkdir()
        (self.brands / "broken/profile.yml").write_text("brand: broken\n")
        r = self.run_cmd([self.engine / "run-all.sh", "weekly"])
        self.assertEqual(self.calls_made(), ["run-blog.sh --brand benjis"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("profile.py", [e["event"]["tags"]["route"] for e in self.events()])

    def test_unknown_job_is_a_usage_error(self):
        self.assertEqual(self.run_cmd([self.engine / "run-all.sh", "nope"]).returncode, 2)


class RunSocialTests(EngineCase):
    def test_non_dry_disabled_profile_exits_0(self):
        r = self.run_cmd([ENGINE / "run-social.sh", "--brand", "field-services"])
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "profile field-services disabled"))

    def test_logs_and_lock_go_to_the_profile_logs_dir(self):
        engine = self.tmp / "engine"
        shutil.copytree(ENGINE, engine, ignore=shutil.ignore_patterns("tests", "__pycache__"))
        (engine / "blog_social_scheduler.py").write_text(
            f"import sys\nopen({str(self.tmp / 'args')!r}, 'w').write(' '.join(sys.argv[1:]))\nprint('oops', file=sys.stderr)\n")
        d = self.profiles({"benjis": {"logs.dir": "~/elsewhere"}})
        r = self.run_cmd([engine / "run-social.sh", "--brand", "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.tmp / "args").read_text().split(), ["--brand", "benjis"])
        self.assertTrue((self.home / "elsewhere/social-scheduler.lock").exists())
        self.assertIn("oops", (self.home / "elsewhere/social-scheduler.log").read_text())


class GrepTests(unittest.TestCase):
    def test_no_home_scripts_paths_outside_install_sh(self):  # AC 1.2
        hits = []
        for p in (REPO / "content/engine").rglob("*"):
            if p.is_file() and p.name != "install.sh" and "__pycache__" not in p.parts:
                t = p.read_text(errors="replace")
                if "$HOME/" + "scripts" in t or "~/" + "scripts" in t:
                    hits.append(str(p.relative_to(REPO)))
        self.assertEqual(hits, [])

    def test_no_brand_word_in_the_engine_agents_or_checker(self):  # AC 2.2, same grep as CI
        r = __import__("subprocess").run(
            ["bash", "-c", "grep -rniE \"benji|toronto|vancouver|madrid|newwebsite|1LjioGV48XSVPXTtvBET3|40\\+ years|"
                           "500\\+|care visit|refresh visit|Talk to\" content/engine agents/blog-writer.md "
                           "agents/blog-publisher.md skills/blog-seo-aeo | grep -v '^content/engine/tests/'"],
            capture_output=True, text=True, cwd=REPO)
        self.assertEqual(r.stdout, "")


if __name__ == "__main__":
    unittest.main()
