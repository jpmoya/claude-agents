"""Observability: errors are captured with release/environment/route/brand tags, scrubbed, Slack rate-limited."""
import json, subprocess, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import ENGINE, EngineCase  # noqa: E402

REPORT = ENGINE / "report_error.py"
HEAD = subprocess.run(["git", "-C", str(ENGINE), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
# token-shaped strings that must never reach a payload (assembled at run time so no literal token sits in the repo)
SECRETS = [
    "Abcdefghijklmnopqrstuvwxyz0123456789_ABCDEFG",              # 43 word chars, Buffer-token shape
    "gh" + "p_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8",          # GitHub classic token shape
    "github" + "_pat_" + "11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz",  # GitHub fine-grained token shape
    "xo" + "xb-" + "-".join(["1" * 12, "2" * 12, "abcdefABCDEF1234"]),  # Slack bot token shape
    "jp.someone@example.com",                                    # email address
]


class ReportErrorTests(EngineCase):
    def test_forced_profile_failure_writes_one_event_with_all_four_tags(self):
        d = self.profiles({"benjis": {"cadence.hour": 3}})
        r = self.run_cmd(["python3", "-I", ENGINE / "profile.py", "benjis"], CONTENT_PROFILES_DIR=d)
        self.assertEqual(r.returncode, 2)
        ev = self.events()
        self.assertEqual(len(ev), 1, ev)
        e = ev[0]["event"]
        self.assertEqual(e["tags"], {"release": HEAD, "environment": "vm", "route": "profile.py", "brand": "benjis"})
        self.assertEqual((e["release"], e["environment"], e["level"]), (HEAD, "vm", "error"))
        self.assertIn("cadence.hour", e["message"]["formatted"])

    def test_environment_is_ci_under_ci(self):
        r = self.run_cmd(["python3", "-I", REPORT, "--route", "run-blog.sh", "--brand", "benjis", "--message", "x"],
                         GITHUB_ACTIONS="true")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(self.events()[0]["event"]["tags"]["environment"], "ci")

    def test_secrets_never_reach_the_payload(self):
        msg = ("merge failed: Authorization: Bearer " + SECRETS[0] + " token " + SECRETS[1] + " pat " + SECRETS[2]
               + " slack " + SECRETS[3] + " mail " + SECRETS[4] + " dsn https://abc123key@o1.ingest.sentry.io/42"
               + " slug best-low-light-office-plants-2026-winter-guide")
        self.run_cmd(["python3", "-I", REPORT, "--route", "run-blog.sh", "--brand", "benjis", "--message", msg])
        raw = self.sink.read_text()
        for s in SECRETS + ["abc123key"]:
            self.assertNotIn(s, raw)
        self.assertIn("best-low-light-office-plants-2026-winter-guide", raw, "hyphenated slugs are kept")
        self.assertIn("merge failed", raw)

    def test_slack_is_one_message_per_brand_and_route_per_hour(self):
        for brand, route in [("benjis", "run-blog.sh"), ("benjis", "run-blog.sh"), ("field-services", "run-blog.sh"),
                             ("benjis", "blog_social_scheduler.py")]:
            self.run_cmd(["python3", "-I", REPORT, "--route", route, "--brand", brand, "--message", "boom"])
        slack = [e["slack"] for e in self.events()]
        self.assertEqual(len(slack), 4, "every error still reaches Sentry")
        self.assertIsNotNone(slack[0])
        self.assertIsNone(slack[1], "second benjis/run-blog.sh alert within the hour is suppressed")
        self.assertIsNotNone(slack[2])
        self.assertIsNotNone(slack[3])
        self.assertIn("[benjis] run-blog.sh", slack[0])

    def test_no_sink_and_no_config_is_a_silent_no_op(self):
        env = self.env()
        del env["REPORT_ERROR_SINK"]
        r = subprocess.run(["python3", "-I", str(REPORT), "--route", "x", "--brand", "b", "--message", "m"],
                           capture_output=True, text=True, env=env, timeout=60)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_envelope_body_shape(self):
        sys.path.insert(0, str(ENGINE))
        import report_error
        sent = {}

        class Resp:
            def read(self):
                return b"{}"

        def fake_urlopen(req, timeout=None):
            sent["url"], sent["body"], sent["headers"] = req.full_url, req.data.decode(), dict(req.header_items())
            return Resp()

        orig = report_error.urllib.request.urlopen
        report_error.urllib.request.urlopen = fake_urlopen
        try:
            ev = report_error.build_event("run-blog.sh", "benjis", "boom " + SECRETS[0])
            report_error._send_sentry("https://pubkey@o0.ingest.sentry.test/42", ev)
        finally:
            report_error.urllib.request.urlopen = orig
        self.assertEqual(sent["url"], "https://o0.ingest.sentry.test/api/42/envelope/")
        lines = sent["body"].split("\n")
        self.assertEqual(json.loads(lines[1]), {"type": "event"})
        self.assertEqual(json.loads(lines[2])["tags"]["brand"], "benjis")
        self.assertNotIn(SECRETS[0], sent["body"])
        self.assertIn("sentry_key=pubkey", sent["headers"]["X-sentry-auth"])


if __name__ == "__main__":
    unittest.main()
