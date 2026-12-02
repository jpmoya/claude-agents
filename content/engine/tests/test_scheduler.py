"""blog_social_scheduler.py: pinned Buffer organisation (fail closed), per-brand dedupe, brand on state rows."""
import json, subprocess, sys, textwrap, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import ENGINE, PINNED, EngineCase  # noqa: E402

SCHED = ENGINE / "blog_social_scheduler.py"
OTHER = "5f0000000000000000000abc"
POST = textwrap.dedent("""\
    ---
    title: "{title}"
    shortAnswer: "Plants near a radiator dry out faster in winter. Move them a metre away and check the soil weekly."
    faq:
      - question: "How far from a radiator should a plant sit?"
        answer: "About a metre keeps most foliage plants out of the hot, dry air that rises from it."
    ---

    Every winter the plants by the radiator suffer first. Moving them a metre away helps most of them.
    """)


def channels(prefix):
    return [{"id": f"{prefix}-{s}", "service": s, "name": f"{prefix} {s}", "isDisconnected": False, "isLocked": False}
            for s in ("facebook", "linkedin", "instagram")]


class SchedulerFixtureCase(EngineCase):
    def setUp(self):
        super().setUp()
        claude = self.home / ".local/bin/claude"  # copy generation fails: the template text is used
        claude.parent.mkdir(parents=True)
        claude.write_text("#!/bin/bash\nexit 1\n")
        claude.chmod(0o755)
        posts = self.tmp / "posts"
        posts.mkdir()
        prs = []
        for n, slug in enumerate(("x", "y"), 1):
            (posts / f"{slug}.mdx").write_text(POST.format(title=f"Radiators and office plants, part {slug}"))
            prs.append({"number": n, "headRefName": f"blog/{slug}", "mergedAt": "2026-12-01T15:00:00Z",
                        "files": [{"filename": f"content/blog/{slug}.mdx", "status": "added"}]})
        http = {}
        for dom in ("https://www.benjis.com", "https://fieldservices.invalid"):
            http[f"{dom}/blog"] = [200, "text/html"]
            for slug in ("x", "y"):
                http[f"{dom}/blog/{slug}"] = [200, "text/html"]
                http[f"{dom}/images/blog/{slug}.jpg"] = [200, "image/jpeg"]
        self.files = {"SCHED_NOW": "2026-12-02 09:10", "SCHED_POSTS_DIR": posts,
                      "SCHED_PRS_FILE": self.json("prs.json", prs), "SCHED_HTTP_FILE": self.json("http.json", http),
                      "SCHED_STATE_FILE": self.json("state.json", [
                          {"slug": "x", "channel": "facebook", "dueAt": "2026-12-02T15:00:00Z", "bufferPostId": "legacy-1"},
                          {"brand": "field-services", "slug": "y", "channel": "facebook", "extract": 1,
                           "dueAt": "2026-12-02T15:00:00Z", "bufferPostId": "fs-1"}])}

    def json(self, name, data):
        p = self.tmp / name
        p.write_text(json.dumps(data))
        return p

    def buffer(self, orgs):
        return self.json("buffer.json", {"organizations": orgs, "channels": [], "posts": []})

    def sched(self, brand, buffer_file, profiles=None):
        env = dict(self.files, SCHED_BUFFER_FILE=buffer_file)
        if profiles:
            env["CONTENT_PROFILES_DIR"] = profiles
        r = self.run_cmd(["python3", "-I", SCHED, "--dry-run", "--no-gate", "--brand", brand], **env)
        return r


class PinnedOrganisationTests(SchedulerFixtureCase):
    def test_pinned_org_listed_second_gets_every_post(self):
        buf = self.buffer([{"id": OTHER, "channels": channels("first-org"), "posts": []},
                           {"id": PINNED, "channels": channels("pinned-org"), "posts": []}])
        r = self.sched("benjis", buf)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        scheduled = [l for l in r.stdout.splitlines() if "WOULD SCHEDULE" in l]
        self.assertTrue(scheduled, r.stdout)
        self.assertTrue(all("(channel pinned-org " in l for l in scheduled), scheduled)
        self.assertNotIn("first-org", r.stdout)

    def test_pinned_org_absent_blocks_everything(self):
        buf = self.buffer([{"id": OTHER, "channels": channels("first-org"), "posts": []}])
        r = self.sched("benjis", buf)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"BUFFER BLOCKED: organization {PINNED} not on the account", r.stdout)
        self.assertNotIn("WOULD SCHEDULE", r.stdout)

    def test_null_org_blocks_everything(self):
        d = self.profiles({"field-services": {"enabled": True}})
        buf = self.buffer([{"id": OTHER, "channels": channels("first-org"), "posts": []}])
        r = self.sched("field-services", buf, d)
        self.assertIn("BUFFER BLOCKED: organization null not on the account", r.stdout)
        self.assertNotIn("WOULD SCHEDULE", r.stdout)


class PerBrandDedupeTests(SchedulerFixtureCase):
    def setUp(self):
        super().setUp()
        self.d = self.profiles({"field-services": {"buffer.organization_id": OTHER,
                                                   "buffer.channels": [{"service": "facebook"}, {"service": "linkedin"}]}})
        self.buf = self.buffer([{"id": PINNED, "channels": channels("benjis-org"), "posts": []},
                                {"id": OTHER, "channels": channels("fs-org"), "posts": []}])

    def test_legacy_row_is_a_benjis_duplicate(self):
        out = self.sched("benjis", self.buf, self.d).stdout
        self.assertIn("x: facebook extract 1 2026-12-02T15:00:00Z already in scheduled-social.json, skipped", out)
        self.assertNotIn("WOULD SCHEDULE x facebook (channel benjis-org facebook) extract 1", out)

    def test_field_services_row_does_not_block_benjis(self):
        out = self.sched("benjis", self.buf, self.d).stdout
        self.assertIn("WOULD SCHEDULE y facebook (channel benjis-org facebook) extract 1", out)

    def test_legacy_benjis_row_does_not_block_field_services(self):
        out = self.sched("field-services", self.buf, self.d).stdout
        self.assertIn("WOULD SCHEDULE x facebook (channel fs-org facebook) extract 1", out)
        self.assertNotIn("x: facebook extract 1", out)
        self.assertIn("y: facebook extract 1 2026-12-02T16:00:00Z already in scheduled-social.json, skipped", out)
        self.assertNotIn("WOULD SCHEDULE y facebook (channel fs-org facebook) extract 1", out)

    def test_field_services_uses_its_own_slots_and_domain(self):
        out = self.sched("field-services", self.buf, self.d).stdout
        # 11:00 America/Toronto = 16:00Z in December; extract 2 on the first Tuesday after 2026-12-02
        self.assertIn("WOULD SCHEDULE x linkedin (channel fs-org linkedin) extract 1 mode customScheduled dueAt "
                      "2026-12-02T16:00:00Z", out)
        self.assertIn("extract 2 mode customScheduled dueAt 2026-12-08T16:00:00Z", out)
        self.assertIn("https://fieldservices.invalid/blog/x", out)
        self.assertNotIn("instagram", out)


DRIVER = textwrap.dedent("""\
    import json, sys
    sys.path.insert(0, sys.argv[1])
    orgs, brand = json.loads(sys.argv[2]), sys.argv[3]
    sys.argv = ["blog_social_scheduler.py", "--no-gate", "--brand", brand]
    import blog_social_scheduler as s
    calls = []
    def gql(query, variables=None):
        if "organizations" in query:
            return {"data": {"account": {"organizations": [{"id": o} for o in orgs]}}}
        if "channels(" in query:
            o = variables["o"]
            return {"data": {"channels": [{"id": f"{o}-{svc}", "service": svc, "name": f"{o} {svc}"}
                                          for svc in ("facebook", "linkedin", "instagram")]}}
        if "posts(" in query:
            return {"data": {"posts": {"edges": [], "pageInfo": {"hasNextPage": False, "endCursor": None}}}}
        if "createPost" in query:
            calls.append(variables["input"])
            return {"data": {"createPost": {"__typename": "PostActionSuccess",
                                            "post": {"id": f"bp-{len(calls)}", "status": "scheduled"}}}}
        raise AssertionError(query)
    s.gql = gql
    s.merged_blog_prs = lambda: [{"number": 1, "headRefName": "blog/x", "mergedAt": "2026-12-01T15:00:00Z"}]
    s.pr_added_post = lambda pr, slug: True
    s.http_probe = lambda url: (200, "image/jpeg" if url.endswith(".jpg") else "text/html", url.split(".com", 1)[-1].split(".invalid", 1)[-1])
    s.on_listing = lambda slug: True
    s.read_post_raw = lambda slug: ({"title": "Radiators and office plants", "shortAnswer": "Plants near a radiator dry out. Move them away."}, "Body text here for the article.")
    def no_claude(*a, **k):
        raise RuntimeError("no claude in tests")
    s.run_claude = no_claude
    import datetime as _dt
    class FakeDT(_dt.datetime):
        @classmethod
        def now(cls, tz=None):
            return _dt.datetime(2026, 12, 2, 14, 10, tzinfo=_dt.timezone.utc).astimezone(tz) if tz else _dt.datetime(2026, 12, 2, 14, 10)
    s.datetime = FakeDT
    rc = s.main()
    print(json.dumps({"rc": rc, "calls": calls}))
    """)


class LiveSchedulerTests(EngineCase):
    """Non-dry run with every network call replaced in-process (Buffer GraphQL mocked)."""

    def setUp(self):
        super().setUp()
        tok = self.home / ".config/blog-pipeline/buffer.token"
        tok.parent.mkdir(parents=True)
        tok.write_text("FAKEtoken0123456789FAKEtoken0123456789abc\n")
        (self.tmp / "driver.py").write_text(DRIVER)

    def drive(self, orgs, brand="benjis", **env):
        r = self.run_cmd(["python3", "-I", self.tmp / "driver.py", ENGINE, json.dumps(orgs), brand], **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return json.loads(r.stdout.splitlines()[-1])

    def state(self):
        p = self.home / "dev/benjis-content-engine/pipeline/state/scheduled-social.json"
        return json.loads(p.read_text())

    def log(self):
        return (self.home / "logs/blog-autopublish/social-scheduler.log").read_text()

    def test_absent_pinned_org_makes_zero_create_calls_and_is_reported(self):
        out = self.drive([OTHER])
        self.assertEqual((out["rc"], out["calls"]), (0, []))
        self.assertIn(f"BUFFER BLOCKED: organization {PINNED} not on the account", self.log())
        self.assertEqual(self.state(), [])
        tags = [e["event"]["tags"] for e in self.events()]
        self.assertEqual([(t["route"], t["brand"]) for t in tags], [("blog_social_scheduler.py", "benjis")])

    def test_pinned_second_org_receives_the_posts_and_rows_carry_brand(self):
        out = self.drive([OTHER, PINNED])
        self.assertEqual(out["rc"], 0)
        self.assertEqual(len(out["calls"]), 6)
        self.assertTrue(all(c["channelId"].startswith(PINNED + "-") for c in out["calls"]), out["calls"])
        rows = self.state()
        self.assertEqual(len(rows), 6)
        self.assertTrue(all(r["brand"] == "benjis" and r["bufferPostId"] for r in rows), rows)
        ig = [c for c in out["calls"] if c["channelId"].endswith("instagram")]
        self.assertEqual(ig[0]["assets"], [{"image": {"url": "https://www.benjis.com/images/blog/x.jpg"}}])

    def test_second_run_schedules_nothing(self):
        self.drive([PINNED])
        out = self.drive([PINNED])
        self.assertEqual(out["calls"], [])


class DisabledProfileBufferTests(SchedulerFixtureCase):
    """A disabled profile never reaches Buffer: non-dry it stops at once; dry-run reads Buffer only from a fixture."""

    def setUp(self):
        super().setUp()
        self.token_dir = self.tmp / "token-is-a-directory"  # any attempt to read the token fails loudly
        self.token_dir.mkdir()
        self.fs = self.profiles({"field-services": {"buffer.organization_id": PINNED,
                                                    "buffer.token_file": str(self.token_dir)}})

    def test_dry_run_without_a_buffer_fixture_does_not_read_buffer(self):
        r = self.run_cmd([ENGINE / "run-social.sh", "--brand", "field-services", "--dry-run", "--no-gate"],
                         CONTENT_PROFILES_DIR=self.fs, **self.files)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("profile field-services disabled: Buffer not read", r.stdout)
        self.assertNotIn("BUFFER BLOCKED", r.stdout)
        self.assertNotIn("WOULD SCHEDULE", r.stdout)
        self.assertEqual(self.events(), [])

    def test_dry_run_never_calls_the_buffer_api(self):
        driver = textwrap.dedent("""\
            import json, sys
            sys.path.insert(0, sys.argv[1])
            sys.argv = ["blog_social_scheduler.py", "--dry-run", "--no-gate", "--brand", "field-services"]
            import blog_social_scheduler as s
            calls = []
            s.gql = lambda q, v=None: calls.append(q) or {}
            s.buffer_snapshot = lambda: calls.append("snapshot") or ({}, [], None)
            rc = s.main()
            print(json.dumps({"rc": rc, "calls": calls}))
            """)
        (self.tmp / "driver.py").write_text(driver)
        r = self.run_cmd(["python3", "-I", self.tmp / "driver.py", ENGINE], CONTENT_PROFILES_DIR=self.fs, **self.files)
        out = json.loads(r.stdout.splitlines()[-1])
        self.assertEqual(out, {"rc": 0, "calls": []}, r.stdout + r.stderr)

    def test_dry_run_with_a_buffer_fixture_still_reads_the_fixture(self):
        r = self.sched("field-services", self.buffer([{"id": PINNED, "channels": channels(PINNED), "posts": []}]),
                       profiles=self.fs)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("Buffer not read", r.stdout)
        self.assertIn("WOULD SCHEDULE", r.stdout)

    def test_non_dry_scheduler_stops_before_anything_else(self):
        r = self.run_cmd([sys.executable, "-I", SCHED, "--no-gate", "--brand", "field-services"],
                         CONTENT_PROFILES_DIR=self.fs, PATH="/nonexistent")  # no gh, git or curl reachable either
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = (self.home / "logs/blog-autopublish/field-services/social-scheduler.log")
        self.assertIn("profile field-services disabled", log.read_text() if log.exists() else r.stderr)
        self.assertNotIn("BUFFER", (log.read_text() if log.exists() else "") + r.stderr)
        self.assertEqual(self.events(), [])


class ScrubTests(unittest.TestCase):
    def test_scheduler_scrub_hides_the_loaded_token(self):
        r = subprocess.run(["python3", "-I", "-c", textwrap.dedent(f"""\
            import sys; sys.path.insert(0, {str(ENGINE)!r})
            import blog_social_scheduler as s
            s._token = "SECRETtoken123"
            print(s.scrub("auth SECRETtoken123 failed"))""")], capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "auth <token> failed")


if __name__ == "__main__":
    unittest.main()
