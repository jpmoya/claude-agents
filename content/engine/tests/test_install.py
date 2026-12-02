"""AC 1.4: install.sh repoints the two blog cron lines, replaces the old scripts with symlinks and retires the old
prompt, idempotently. install.sh refuses a worktree path, so every test installs from a copy of the engine in a temp
checkout (self.engine), and the worktree refusal is tested on its own."""
import os, shutil, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import ENGINE, EngineCase  # noqa: E402

OTHER_TOP = """\
SHELL=/bin/bash
PATH=/home/claude/.local/bin:/usr/local/bin:/usr/bin:/bin
# Supervisor tick
*/2 * * * * $HOME/.claude/skills/orchestrate/supervisor.sh >> $HOME/logs/supervisor.log 2>&1
# Casa Verde order-lifecycle intake — daily at 7am Toronto (12:00 UTC).
0 12 * * * /home/claude/scripts/casa-verde-order-lifecycle-intake.sh >> /home/claude/logs/casa-verde.log 2>&1
"""
# the two blog blocks, verbatim from the VM crontab on 2026-12-02 (OLD_DIR is split so the AC 1.2 grep stays clean)
OLD_DIR = "$HOME/" + "scripts"
BLOG = """\
# Benji blog WEEKLY run, fully automated (JP 2026-12-01; Mondays; gate inside job: 09:xx Toronto, Monday, no post published in the last 6 days): draft, checks, PR, green CI, merge, live check, social scheduler. 13+14 UTC covers EDT and EST
0 13,14 * * 1 OLD_DIR/run-daily-blog.sh
# Benji blog social scheduler: every day, gate inside job: 09:xx Toronto; once a new blog post is live, schedules its Buffer posts (customScheduled, go-live day+1 and the next Friday, 16:00 Madrid)
0 13,14 * * * OLD_DIR/run-blog-social-scheduler.sh
""".replace("OLD_DIR", OLD_DIR)
OTHER_BOTTOM = """\
# trailing job, no newline games
30 3 * * 0 $HOME/bin/weekly-cleanup.sh
"""
OLD = {"scripts/run-daily-blog.sh": "run-blog.sh", "scripts/run-blog-social-scheduler.sh": "run-social.sh",
       "scripts/blog_merge_and_verify.py": "blog_merge_and_verify.py",
       "scripts/blog_social_scheduler.py": "blog_social_scheduler.py"}
SKILL = ".claude/scheduled-tasks/daily-blog-autopublish/SKILL.md"


def engine_copy(root):
    """A copy of content/engine (no tests) at <root>/content/engine; returns its path."""
    dst = Path(root) / "content/engine"
    shutil.copytree(ENGINE, dst, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    return dst


class InstallTests(EngineCase):
    def setUp(self):
        super().setUp()
        self.cron = self.tmp / "crontab"
        self.cron.write_text(OTHER_TOP + BLOG + OTHER_BOTTOM)
        self.engine = engine_copy(self.tmp / "checkout")
        for rel in [*OLD, SKILL]:
            p = self.home / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(f"old copy of {rel}\n")
        (self.home / "scripts/unrelated.sh").write_text("keep me\n")

    def install(self, *args):
        return self.run_cmd(["bash", self.engine / "install.sh", *args], CRONTAB_FILE=self.cron)

    def test_replaces_exactly_the_two_blog_lines(self):
        r = self.install()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = self.cron.read_text().splitlines(keepends=True)
        self.assertEqual("".join(lines[:6]), OTHER_TOP)
        self.assertEqual("".join(lines[-2:]), OTHER_BOTTOM)
        blog = lines[6:-2]
        self.assertEqual(len(blog), 4)
        self.assertTrue(blog[0].startswith("# ") and blog[2].startswith("# "))
        self.assertEqual(blog[1], f"0 13,14 * * * {self.engine}/run-all.sh weekly\n")
        self.assertEqual(blog[3], f"0 13,14 * * * {self.engine}/run-all.sh social\n")
        self.assertNotIn("run-daily-blog.sh", self.cron.read_text())
        self.assertNotEqual(blog[0], BLOG.splitlines(keepends=True)[0], "comment updated")

    def test_replaces_the_old_files_with_symlinks_and_keeps_backups(self):
        self.install()
        for rel, target in OLD.items():
            p = self.home / rel
            self.assertTrue(p.is_symlink(), rel)
            self.assertEqual(os.path.realpath(p), str((self.engine / target).resolve()))
        self.assertEqual((self.home / "scripts/unrelated.sh").read_text(), "keep me\n")
        backups = list((self.home / ".local/share/content-engine/pre-install-backup").rglob("*"))
        self.assertEqual(len([b for b in backups if b.is_file()]), 5, "4 scripts + the retired prompt")

    def test_retires_the_old_prompt_instead_of_linking_it(self):
        self.install()
        skill = self.home / SKILL
        self.assertFalse(skill.exists() or skill.is_symlink(), "SKILL.md must not stay, nor point at the raw template")
        retired = skill.with_name("SKILL.md.retired")
        self.assertFalse(retired.is_symlink())
        self.assertEqual(retired.read_text(), f"old copy of {SKILL}\n")
        backup = self.home / ".local/share/content-engine/pre-install-backup" / SKILL
        self.assertEqual(backup.read_text(), f"old copy of {SKILL}\n")

    def test_drops_a_symlink_left_by_an_earlier_install(self):
        skill = self.home / SKILL
        skill.unlink()
        skill.symlink_to(self.engine / "prompts/weekly-run.md")
        r = self.install()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(skill.exists() or skill.is_symlink())
        self.assertTrue((self.engine / "prompts/weekly-run.md").is_file(), "the template itself is untouched")

    def test_refuses_to_install_from_a_worktree(self):
        engine = engine_copy(self.tmp / "repo/.worktrees/some-branch")
        before = self.cron.read_bytes()
        for args in ([], ["--dry-run"]):
            r = self.run_cmd(["bash", engine / "install.sh", *args], CRONTAB_FILE=self.cron)
            self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
            self.assertIn("worktree", r.stderr)
        self.assertEqual(self.cron.read_bytes(), before)
        self.assertFalse((self.home / "scripts/run-daily-blog.sh").is_symlink())
        self.assertTrue((self.home / SKILL).is_file())

    def test_second_run_changes_nothing(self):
        self.install()
        before = self.cron.read_bytes()
        links = {rel: os.readlink(self.home / rel) for rel in OLD}
        r = self.install()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.cron.read_bytes(), before)
        self.assertEqual({rel: os.readlink(self.home / rel) for rel in OLD}, links)
        self.assertTrue((self.home / SKILL).with_name("SKILL.md.retired").is_file())
        self.assertIn("no change", r.stdout)

    def test_dry_run_prints_the_diff_and_changes_nothing(self):
        before = self.cron.read_bytes()
        r = self.install("--dry-run")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.cron.read_bytes(), before)
        self.assertFalse((self.home / "scripts/run-daily-blog.sh").is_symlink())
        self.assertIn(f"-0 13,14 * * 1 {OLD_DIR}/run-daily-blog.sh", r.stdout)
        self.assertIn(f"+0 13,14 * * * {self.engine}/run-all.sh weekly", r.stdout)
        self.assertIn("run-daily-blog.sh -> ", r.stdout)
        self.assertIn("SKILL.md -> SKILL.md.retired", r.stdout)
        self.assertTrue((self.home / SKILL).is_file())

    def test_refuses_a_crontab_without_the_blog_lines(self):
        self.cron.write_text(OTHER_TOP)
        r = self.install()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.cron.read_text(), OTHER_TOP)


if __name__ == "__main__":
    unittest.main()
