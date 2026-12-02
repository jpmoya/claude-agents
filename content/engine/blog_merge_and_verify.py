#!/usr/bin/env python3
"""Merge a blog PR once CI is green, then confirm the post is live. Used by the weekly run (run-blog.sh).

Usage: blog_merge_and_verify.py <pr-number> [--brand <b>] [--dry-run]

The brand profile (profile.py; default content/brands/DEFAULT) gives the site repo, domain, blog path, posts and
images dirs and the User-Agent.
Guards (any failure = HOLD, nothing merged): PR is open, not a draft, base main, head blog/<slug>, only touches
<posts_dir>/<slug>.mdx and <images_dir>/<slug>.jpg (and adds the .mdx), mergeable, and EVERY check is finished
and green with the check named `ci` present (main has no branch protection, so this script is the gate).
Then: squash-merge pinned to the head commit that was checked, poll the live URL until 200 (no redirect to another
path) and the slug is listed on the blog index (<domain><blog_path>).

Exit codes: 0 live, 2 usage, 3 hold (guard or CI red), 4 hold (CI still pending/missing after the timeout),
5 merged but not live within the timeout (the daily scheduler schedules the social posts once it is live), 6 merge failed.
Prints one status line per step, never a token.

--dry-run: reads GitHub read-only, never merges, never sleeps long; prints "WOULD MERGE" where the merge would happen.
  Dry-run only overrides (ignored otherwise): BLOGMERGE_PR_FILE (JSON as gh pr view --json returns it, plus
  "files": [{"path": ...}] and "filesAdded": [paths]), BLOGMERGE_HTTP_FILE (JSON {url: [status, body-or-""]}).
Timeouts (seconds, env): BLOGMERGE_CI_TIMEOUT (default 2400), BLOGMERGE_LIVE_TIMEOUT (default 1500), BLOGMERGE_POLL (30).
"""
import json, os, subprocess, sys, time, urllib.request, urllib.error
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import profile as brand_profile  # noqa: E402  (content/engine/profile.py, not the stdlib profiler)

REPO = SITE = BLOG = POSTS = IMAGES = USER_AGENT = None  # set from the brand profile by configure()
DRY = "--dry-run" in sys.argv
CI_TIMEOUT = int(os.environ.get("BLOGMERGE_CI_TIMEOUT", "2400"))
LIVE_TIMEOUT = int(os.environ.get("BLOGMERGE_LIVE_TIMEOUT", "1500"))
POLL = int(os.environ.get("BLOGMERGE_POLL", "30"))
GOOD = {"SUCCESS", "SKIPPED", "NEUTRAL"}


def configure(p):
    global REPO, SITE, BLOG, POSTS, IMAGES, USER_AGENT
    REPO, SITE, BLOG = p["site"]["repo"], p["domain"], p["derived"]["blog_url"][len(p["domain"]):]
    POSTS, IMAGES, USER_AGENT = p["site"]["posts_dir"], p["site"]["images_dir"], p["user_agent"]


def say(msg):
    print(f"{time.strftime('%FT%TZ', time.gmtime())} {'[dry-run] ' if DRY else ''}{msg}", flush=True)


def dry(name):
    return os.environ.get(name) if DRY else None


def gh_json(args):
    return json.loads(subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=90, check=True).stdout)


def get_pr(num):
    fx = dry("BLOGMERGE_PR_FILE")
    if fx:
        return json.loads(Path(fx).read_text())
    pr = gh_json(["pr", "view", str(num), "--repo", REPO, "--json",
                  "number,state,isDraft,baseRefName,headRefName,headRefOid,mergeable,files,statusCheckRollup,mergedAt"])
    out = subprocess.run(["gh", "api", "--paginate", f"repos/{REPO}/pulls/{num}/files", "--jq",
                          '.[] | select(.status=="added") | .filename'], capture_output=True, text=True, timeout=90, check=True).stdout
    pr["filesAdded"] = out.split()
    return pr


def guard(pr):
    """Return (slug, None) or (None, reason)."""
    head = pr.get("headRefName", "")
    if pr.get("baseRefName") != "main" or not head.startswith("blog/"):
        return None, f"base/head not main <- blog/<slug> ({pr.get('baseRefName')} <- {head})"
    slug = head[len("blog/"):]
    if pr.get("isDraft"):
        return None, "PR is a draft"
    allowed = {f"{POSTS}/{slug}.mdx", f"{IMAGES}/{slug}.jpg"}
    paths = {f["path"] for f in pr.get("files", [])}
    if not paths or not paths <= allowed or f"{POSTS}/{slug}.mdx" not in pr.get("filesAdded", []):
        return None, f"files outside the post and its hero, or the post is not new: {sorted(paths)}"
    if pr.get("mergeable") == "CONFLICTING":
        return None, "PR has merge conflicts"
    return slug, None


def ci_state(pr):
    """'green' | 'red' | 'pending' (all checks finished and good, and `ci` present)."""
    rows = pr.get("statusCheckRollup") or []
    if not rows:
        return "pending"
    names = []
    for r in rows:
        names.append(r.get("name") or r.get("context") or "")
        status = str(r.get("status") or "COMPLETED").upper()
        concl = str(r.get("conclusion") or r.get("state") or "").upper()
        if status != "COMPLETED" or concl in ("", "PENDING", "EXPECTED"):
            return "pending"
        if concl not in GOOD:
            return "red"
    return "green" if "ci" in names else "pending"


def probe(url):
    """(status, body, final_path); follows redirects so a redirect to another path is visible."""
    fx = dry("BLOGMERGE_HTTP_FILE")
    if fx:
        st, body = json.loads(Path(fx).read_text()).get(url, [404, ""])
        return st, body, urlparse(url).path
    try:
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode("utf-8", "replace"), urlparse(r.geturl()).path
    except urllib.error.HTTPError as e:
        return e.code, "", urlparse(url).path
    except Exception:
        return 0, "", ""


def main():
    argv, brand = sys.argv[1:], None
    if "--brand" in argv:
        i = argv.index("--brand")
        brand = argv[i + 1] if i + 1 < len(argv) else ""
        del argv[i:i + 2]
    args = [a for a in argv if not a.startswith("--")]
    if len(args) != 1 or not args[0].isdigit() or brand == "":
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        return 2
    try:
        configure(brand_profile.load(brand))
    except brand_profile.ProfileError as e:
        print(f"profile {brand or '(default)'}: {e}", file=sys.stderr)
        return 2
    num = int(args[0])
    pr = get_pr(num)
    slug, why = guard(pr)
    if why:
        say(f"HOLD #{num}: {why}")
        return 3
    url = f"{SITE}{BLOG}/{slug}"
    say(f"#{num} {slug}: guards ok, state {pr.get('state')}")

    if pr.get("state") == "MERGED":
        say("already merged, going to the live check")
    elif pr.get("state") != "OPEN":
        say(f"HOLD #{num}: state is {pr.get('state')}")
        return 3
    else:
        deadline = time.time() + CI_TIMEOUT
        while True:
            cs = ci_state(pr)
            if cs == "green":
                say("CI green")
                break
            if cs == "red":
                say(f"HOLD #{num}: a CI check failed, not merging")
                return 3
            if DRY or time.time() > deadline:
                say(f"HOLD #{num}: CI not finished and green {'(dry-run fixture)' if DRY else f'after {CI_TIMEOUT}s'}, not merging")
                return 4
            say("CI pending, waiting")
            time.sleep(POLL)
            pr = get_pr(num)
            if (g := guard(pr))[1]:
                say(f"HOLD #{num}: {g[1]}")
                return 3
        if DRY:
            say(f"WOULD MERGE #{num} (squash, pinned to {str(pr.get('headRefOid'))[:10]}), then wait for {url} to return 200 and appear on {BLOG or '/'}")
        else:
            r = subprocess.run(["gh", "pr", "merge", str(num), "--repo", REPO, "--squash",
                                "--match-head-commit", pr["headRefOid"]], capture_output=True, text=True, timeout=120)
            if r.returncode != 0:
                say(f"MERGE FAILED #{num}: {(r.stderr or r.stdout).strip()[:300]}")
                return 6
            say(f"MERGED #{num}")

    deadline = time.time() + LIVE_TIMEOUT
    while True:
        st, _, path = probe(url)
        if st == 200 and path.rstrip("/") == f"{BLOG}/{slug}":
            ls, body, _ = probe(f"{SITE}{BLOG}")
            if ls == 200 and f"{BLOG}/{slug}" in body:
                say(f"LIVE {url} (200, listed on {BLOG or '/'})")
                return 0
            say(f"{url} is 200, not on {BLOG or '/'} yet")
        else:
            say(f"{url} not live yet (HTTP {st})")
        if DRY or time.time() > deadline:
            say(f"NOT LIVE {'(dry-run fixture)' if DRY else f'after {LIVE_TIMEOUT}s'}: merged, the daily scheduler schedules social once it is live")
            return 5
        time.sleep(POLL)


if __name__ == "__main__":
    sys.exit(main())
