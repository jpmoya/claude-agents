"""#874 AC 3 and AC 4: per-brand insights queue calls.

AC 3: skills/orchestrate/push-insight-queue.sh --brand <b> (default benjis). The seed path defaults to the profile's
seed_file under ~/dev, an explicit path wins, and the push URL gets ?brand=<b> only when <b> is not benjis. The benjis
request is compared byte for byte with the pre-#874 script (fixtures/pre-874/push-insight-queue.sh, a verbatim copy
of the script as it was on main before #874), through a fake curl that records its argv.
AC 4: the rendered weekly prompt for every profile, and agents/blog-writer.md, put the brand on both queue calls.
"""
import json, re, shutil, stat, subprocess, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import ENGINE, REPO, TESTS, EngineCase  # noqa: E402

PUSH = REPO / "skills/orchestrate/push-insight-queue.sh"
PRE_874 = TESTS / "fixtures/pre-874/push-insight-queue.sh"
PROFILE = ENGINE / "profile.py"
BENJIS_SEED = TESTS / "fixtures/benjis/data/seed-insights.md"
FS_SEED = TESTS / "fixtures/field-services/home/dev/benjis-content-engine/docs/research/field-services/seed-insights.md"
BEAT = "https://status.example.test/beat"
TOKEN = "test-token-not-real-0000"
ENDPOINT = "https://status.example.test/insights/queue/push"


def stub(path, body):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


class PushInsightQueueBrandTests(EngineCase):
    def setUp(self):
        super().setUp()
        self.bin = self.tmp / "bin"
        self.curl_log = self.tmp / "curl.log"
        # Records argv NUL-separated, one call per file append; never touches the network.
        stub(self.bin / "curl", 'printf "%s\\0" "$@" >>"$CURL_LOG"; printf "\\n" >>"$CURL_LOG"')
        cfg = self.home / ".claude/pipeline/config.local.sh"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(f"STATUS_PUSH_URL='{BEAT}'\nSTATUS_PUSH_TOKEN='{TOKEN}'\n")

    def seed_at(self, rel, src):
        dest = self.home / "dev" / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(src, dest)
        return dest

    def push(self, script, *args):
        path = f"{self.bin}:{self.env()['PATH']}"
        return self.run_cmd(["bash", script, *args], PATH=path, CURL_LOG=self.curl_log)

    def calls(self):
        """Each curl call's argv, with the snapshot's wall-clock generated_at normalised."""
        if not self.curl_log.exists():
            return []
        out = []
        for chunk in self.curl_log.read_text().split("\0\n"):
            if chunk:
                argv = chunk.split("\0")
                out.append([re.sub(r'"generated_at": "[^"]+"', '"generated_at": "<TS>"', a) for a in argv])
        self.curl_log.unlink()
        return out

    def body(self, argv):
        return json.loads(argv[argv.index("--data-binary") + 1])

    def test_benjis_request_with_a_path_is_byte_identical_to_pre_874(self):
        r = self.push(PRE_874, str(BENJIS_SEED))
        self.assertEqual(r.returncode, 0, r.stderr)
        before = self.calls()
        self.assertEqual(len(before), 1)
        for args in ([str(BENJIS_SEED)], ["--brand", "benjis", str(BENJIS_SEED)], ["--brand=benjis", str(BENJIS_SEED)]):
            r = self.push(PUSH, *args)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.calls(), before, args)
        self.assertEqual(before[0][-1], ENDPOINT)

    def test_benjis_default_path_is_the_profile_seed_file_and_byte_identical_to_pre_874(self):
        self.seed_at("benjis-content-engine/docs/research/seed-insights.md", BENJIS_SEED)
        r = self.push(PRE_874)
        self.assertEqual(r.returncode, 0, r.stderr)
        before = self.calls()
        self.assertEqual(len(before), 1)
        self.assertEqual(len(self.body(before[0])["insights"]), 5)
        r = self.push(PUSH)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.calls(), before)

    def test_field_services_reads_its_profile_seed_and_carries_the_brand_in_the_url(self):
        self.seed_at("benjis-content-engine/docs/research/seed-insights.md", BENJIS_SEED)
        self.seed_at("benjis-content-engine/docs/research/field-services/seed-insights.md", FS_SEED)
        r = self.push(PUSH, "--brand", "field-services")
        self.assertEqual(r.returncode, 0, r.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 1)
        argv = calls[0]
        self.assertEqual(argv[-1], ENDPOINT + "?brand=field-services")
        self.assertIn(f"Authorization: Bearer {TOKEN}", argv)
        ids = [i["id"] for i in self.body(argv)["insights"]]
        self.assertEqual(ids, ["seed-01-recurring-visits-without-a-spreadsheet", "seed-02-proof-of-service-photos"])

    def test_an_explicit_path_wins_over_the_profile_seed(self):
        self.seed_at("benjis-content-engine/docs/research/field-services/seed-insights.md", FS_SEED)
        r = self.push(PUSH, "--brand", "field-services", str(BENJIS_SEED))
        self.assertEqual(r.returncode, 0, r.stderr)
        argv = self.calls()[0]
        self.assertEqual(argv[-1], ENDPOINT + "?brand=field-services")
        self.assertEqual(self.body(argv)["insights"][0]["id"], "seed-01-winter-heating-dry-air-and-office-plants")

    def test_all_ranked_queues_every_ranked_row_and_keeps_the_seed_examples_unchanged(self):
        # The weekly run's --all-ranked: all 12 ranked rows of the benjis table, not only the 5 with a seed example.
        # Rows 1 to 5 are exactly what the default (pre-#874 contract) output carries.
        r = self.push(PUSH, "--dry-run", str(BENJIS_SEED))
        self.assertEqual(r.returncode, 0, r.stderr)
        default = json.loads(r.stdout)["insights"]
        r = self.push(PUSH, "--dry-run", "--all-ranked", str(BENJIS_SEED))
        self.assertEqual(r.returncode, 0, r.stderr)
        ranked = json.loads(r.stdout)["insights"]
        self.assertEqual(len(default), 5)
        self.assertEqual(len(ranked), 12)
        self.assertEqual([i["rank"] for i in ranked], list(range(1, 13)))
        self.assertEqual(ranked[:5], default)
        for item in ranked[5:]:
            self.assertTrue(item["question"].startswith("What should office managers know about "), item["id"])
            self.assertTrue(item["takeaway"].strip(), item["id"])
            self.assertTrue(item["evidence"], item["id"])

    def test_script_parses_under_bash_3_2_so_the_python_heredoc_has_no_apostrophe(self):
        # macOS /bin/bash 3.2 scans the body of $( ... ) for quotes: an apostrophe in a python comment inside the
        # SNAPSHOT heredoc makes the whole script fail to parse there. Guard: no comment line in that block has one.
        lines = PUSH.read_text().splitlines()
        start = next(i for i, l in enumerate(lines) if l.startswith('SNAPSHOT="$(python3'))
        end = next(i for i in range(start + 1, len(lines)) if lines[i] == "PY")
        self.assertEqual([l for l in lines[start + 1:end] if l.strip().startswith("#") and "'" in l], [])
        r = subprocess.run(["/bin/bash", "-n", str(PUSH)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_all_ranked_run_posts_every_row_to_the_brand_queue(self):
        self.seed_at("benjis-content-engine/docs/research/seed-insights.md", BENJIS_SEED)
        r = self.push(PUSH, "--all-ranked", "--brand", "benjis")
        self.assertEqual(r.returncode, 0, r.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][-1], ENDPOINT)
        self.assertEqual(len(self.body(calls[0])["insights"]), 12)

    def test_dry_run_with_a_brand_makes_no_network_call(self):
        self.seed_at("benjis-content-engine/docs/research/field-services/seed-insights.md", FS_SEED)
        r = self.push(PUSH, "--dry-run", "--brand", "field-services")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(json.loads(r.stdout)["insights"]), 2)
        self.assertEqual(self.calls(), [])

    def test_a_brand_with_no_seed_file_is_a_usage_error(self):
        r = self.push(PUSH, "--brand", "field-services")
        self.assertEqual(r.returncode, 2)
        self.assertEqual(r.stdout, "")
        self.assertIn("no seed file for brand 'field-services'", r.stderr)
        self.assertIn("benjis-content-engine/docs/research/field-services/seed-insights.md", r.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_brand_with_no_profile_is_a_usage_error(self):
        for args in (["--brand", "nope"], ["--dry-run", "--brand", "nope"]):
            r = self.push(PUSH, *args)
            self.assertEqual(r.returncode, 2, args)
            self.assertEqual(r.stdout, "")
            self.assertIn("cannot read the brand profile 'nope'", r.stderr)
            self.assertNotIn("Traceback", r.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_profile_with_an_empty_seed_file_is_a_usage_error(self):
        d = self.profiles({"field-services": {"seed_file": ""}})
        r = self.run_cmd(["bash", PUSH, "--brand", "field-services"], CONTENT_PROFILES_DIR=d,
                         PATH=f"{self.bin}:{self.env()['PATH']}", CURL_LOG=self.curl_log)
        self.assertEqual(r.returncode, 2)
        self.assertRegex(r.stderr, r"brand profile 'field-services' has no seed_file|cannot read the brand profile")
        self.assertEqual(self.calls(), [])

    def test_benjis_with_a_missing_seed_file_stays_a_silent_no_op_as_before_874(self):
        for script in (PRE_874, PUSH):
            for args in ([], [str(self.tmp / "missing.md")], ["--dry-run"]):
                r = self.push(script, *args)
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""), (script.name, args))
        self.assertEqual(self.calls(), [])

    def test_bad_brand_or_unknown_flag_is_a_usage_error_with_no_request(self):
        for args in (["--brand", "BENJIS"], ["--brand", "../x"], ["--brand", ""], ["--brand", "a" * 33], ["--brand"],
                     ["--nope"], [str(BENJIS_SEED), str(BENJIS_SEED)]):
            r = self.push(PUSH, *args)
            self.assertEqual(r.returncode, 2, args)
            self.assertNotIn(TOKEN, r.stdout + r.stderr)
        self.assertEqual(self.calls(), [])


class QueueCallsCarryTheBrandTests(EngineCase):
    def test_rendered_weekly_prompt_puts_the_brand_on_both_queue_calls(self):
        for brand in ("benjis", "field-services"):
            r = self.run_cmd(["python3", "-I", PROFILE, brand, "--render", ENGINE / "prompts/weekly-run.md"])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(f'"$BASE/insights/queue/next?brand={brand}"', r.stdout, brand)
            self.assertIn(f"/insights/queue/written?brand={brand}", r.stdout, brand)
            calls = re.findall(r"/insights/queue/(?:next|written)\S*", r.stdout)
            self.assertTrue(calls)
            for c in calls:
                self.assertTrue(c.startswith((f"/insights/queue/next?brand={brand}",
                                              f"/insights/queue/written?brand={brand}")), c)

    def test_blog_writer_passes_the_brand_on_both_queue_calls(self):
        text = (REPO / "agents/blog-writer.md").read_text()
        self.assertIn('"$BASE/insights/queue/next?brand=<brand>"', text)
        self.assertIn('"$BASE/insights/queue/written?brand=<brand>"', text)
        for c in re.findall(r"\$BASE/insights/queue/\S+", text):
            self.assertIn("?brand=<brand>", c)


if __name__ == "__main__":
    unittest.main()
