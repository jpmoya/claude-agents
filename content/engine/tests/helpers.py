"""Shared helpers for the content-engine unit tests (hermetic: temp HOME, temp profiles dir, no network)."""
import json, os, shutil, subprocess, tempfile, unittest
from pathlib import Path

import yaml

TESTS = Path(__file__).resolve().parent
ENGINE = TESTS.parent
REPO = ENGINE.parent.parent
BRANDS = REPO / "content" / "brands"
PINNED = "69e0c970557c8f7d44a05e8b"


class EngineCase(unittest.TestCase):
    """Each test gets a temp dir with a fake HOME; env() is a clean environment pointing at it."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="content-engine-test."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.sink = self.tmp / "report-sink.jsonl"

    def env(self, **extra):
        e = {"HOME": str(self.home), "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "LANG": "C.UTF-8",
             "TMPDIR": str(self.tmp), "REPORT_ERROR_SINK": str(self.sink)}
        e.update({k: str(v) for k, v in extra.items()})
        return e

    def run_cmd(self, cmd, **extra):
        return subprocess.run([str(c) for c in cmd], capture_output=True, text=True, env=self.env(**extra),
                              cwd=str(self.tmp), timeout=120)

    def profiles(self, edits=None):
        """Copy content/brands to a temp profiles dir; edits = {brand: {dotted.key: value}}. Returns the dir."""
        d = self.tmp / "brands"
        if d.exists():
            shutil.rmtree(d)
        shutil.copytree(BRANDS, d)
        for brand, changes in (edits or {}).items():
            f = d / brand / "profile.yml"
            p = yaml.safe_load(f.read_text())
            for dotted, value in changes.items():
                cur = p
                keys = dotted.split(".")
                for k in keys[:-1]:
                    cur = cur[k]
                if value is DELETE:
                    del cur[keys[-1]]
                else:
                    cur[keys[-1]] = value
            f.write_text(yaml.safe_dump(p, allow_unicode=True, sort_keys=False))
        return d

    def events(self):
        if not self.sink.exists():
            return []
        return [json.loads(l) for l in self.sink.read_text().splitlines() if l.strip()]

    def site_repo(self, rel, posts):
        """Git repo at HOME/<rel> with posts {slug: date}; refs/remotes/origin/main set, no remote configured."""
        site = self.home / rel
        (site / "content/blog").mkdir(parents=True)
        for slug, date in posts.items():
            (site / "content/blog" / f"{slug}.mdx").write_text(f'---\ntitle: "{slug}"\ndate: "{date}"\n---\n\nBody.\n')
        g = ["git", "-C", str(site)]
        subprocess.run(g + ["init", "-q", "-b", "main"], check=True)
        subprocess.run(g + ["add", "-A"], check=True)
        subprocess.run(g + ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                            "commit", "-q", "-m", "fixture"], check=True)
        subprocess.run(g + ["update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
        return site

    def write_jsonl(self, path, rows):
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        return path


class _Delete:
    pass


DELETE = _Delete()
