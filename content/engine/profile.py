#!/usr/bin/env python3
"""Load and validate a content-engine brand profile (content/brands/<brand>/profile.yml).

The only YAML parser in the engine: bash and check.mjs read its JSON or shell output.

Usage:
  profile.py [<brand>]                 validated profile as JSON (paths with ~ expanded against $HOME, plus "derived")
  profile.py [<brand>] --shell         the values run-blog.sh / run-social.sh need, as KEY='value' lines (eval-safe)
  profile.py [<brand>] --render <file> render a prompt template: frontmatter stripped, every {{placeholder}} filled
  profile.py [<brand>] --writer        the writer agent this brand's next post goes to, and the posts left on the override
  profile.py --list                    every profile directory name
  profile.py --list-enabled            enabled, valid profiles (an invalid one is reported, skipped, and exits 3)
  profile.py --default                 the brand used when none is given (content/brands/DEFAULT)

<brand> defaults to the one named in content/brands/DEFAULT. The profiles dir is content/brands next to this
engine, or $CONTENT_PROFILES_DIR. Exit 0 ok, 2 invalid profile or usage (the failing field is named on stderr and
reported through report_error.py), 3 --list-enabled skipped an invalid profile.
"""
import json, os, re, shlex, sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import yaml

ENGINE = Path(__file__).resolve().parent
WEEKDAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
CRON_UTC_HOURS = {13, 14}  # run-all.sh fires at 13:00 and 14:00 UTC
SERVICES = {"facebook", "linkedin", "instagram"}
STOCK_POLICIES = {"unsplash-fallback", "none"}
DEFAULT_WRITER = "blog-writer"
WRITTEN_RESULTS = {"pr_opened", "held"}  # a daily run-log line with a slug and one of these = a post was written
PATH_KEYS = [("site", "clone"), ("state", "dir"), ("logs", "dir"), ("content_engine_dir",), ("buffer", "token_file")]


class ProfileError(Exception):
    pass


def profiles_dir():
    return Path(os.environ.get("CONTENT_PROFILES_DIR") or ENGINE.parent / "brands")


def default_brand():
    f = profiles_dir() / "DEFAULT"
    try:
        name = f.read_text().strip()
    except OSError:
        raise ProfileError(f"no default brand: {f} is missing")
    if not name:
        raise ProfileError(f"no default brand: {f} is empty")
    return name


def list_brands():
    d = profiles_dir()
    return sorted(p.name for p in d.iterdir() if p.is_dir() and not p.name.startswith(".")) if d.is_dir() else []


def _get(d, dotted):
    cur = d
    for k in dotted.split("."):
        if not isinstance(cur, dict) or k not in cur:
            raise ProfileError(f"{dotted}: missing")
        cur = cur[k]
    return cur


def _req(d, dotted, types, allow_none=False):
    v = _get(d, dotted)
    if v is None and allow_none:
        return v
    if isinstance(v, bool) and bool not in (types if isinstance(types, tuple) else (types,)):
        raise ProfileError(f"{dotted}: must be {_tname(types)}, got {v!r}")
    if not isinstance(v, types):
        raise ProfileError(f"{dotted}: must be {_tname(types)}, got {v!r}")
    if isinstance(v, str) and not v.strip():
        raise ProfileError(f"{dotted}: must not be empty")
    return v


def _tname(types):
    types = types if isinstance(types, tuple) else (types,)
    return " or ".join({str: "a string", int: "an integer", float: "a number", bool: "true/false",
                        list: "a list", dict: "a mapping"}[t] for t in types)


def _zone(d, dotted):
    name = _req(d, dotted, str)
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError):
        raise ProfileError(f"{dotted}: unknown timezone {name!r}")


def validate(p, brand):
    if not isinstance(p, dict):
        raise ProfileError("profile.yml must be a mapping")
    if _req(p, "brand", str) != brand:
        raise ProfileError(f"brand: is {p['brand']!r} but the directory is {brand!r}")
    _req(p, "enabled", bool)
    for k in ("display_name", "about", "site.repo", "site.clone", "site.posts_dir", "site.images_dir",
              "state.dir", "state.run_log", "state.social", "logs.dir", "content_engine_dir",
              "tone_file", "seed_file", "site_rules_file", "buffer.token_keychain", "buffer.token_file",
              "cta.text_pattern", "cta.label", "photos.hero", "user_agent", "fallback_link"):
        _req(p, k, str)
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", p["site"]["repo"]):
        raise ProfileError("site.repo: must be <owner>/<repo>")
    if not re.fullmatch(r"https://[^/\s]+", _req(p, "domain", str)):
        raise ProfileError("domain: must be https://<host> with no path or trailing slash")
    if not re.fullmatch(r"/[^\s]*[^/\s]|/", _req(p, "blog_path", str)):
        raise ProfileError("blog_path: must start with / and have no trailing slash")
    cad_tz = _zone(p, "timezones.cadence")
    _zone(p, "timezones.post_date")
    _zone(p, "timezones.social")
    wd = _req(p, "cadence.weekday", int)
    if not 1 <= wd <= 7:
        raise ProfileError("cadence.weekday: must be an ISO weekday 1-7")
    hour = _req(p, "cadence.hour", int)
    if not 0 <= hour <= 23:
        raise ProfileError("cadence.hour: must be 0-23")
    for when in (datetime(2026, 1, 15, hour), datetime(2026, 7, 15, hour)):  # winter and summer offsets
        utc_h = when.replace(tzinfo=cad_tz).astimezone(ZoneInfo("UTC")).hour
        if utc_h not in CRON_UTC_HOURS:
            raise ProfileError(f"cadence.hour: {hour:02d}:00 {p['timezones']['cadence']} is {utc_h:02d}:00 UTC on "
                               f"{when:%Y-%m-%d}; cron runs only at 13:00 and 14:00 UTC, so it must fall in one of "
                               f"them in both DST states")
    if _req(p, "cadence.min_days_between_posts", int) < 0:
        raise ProfileError("cadence.min_days_between_posts: must be >= 0")
    org = _req(p, "buffer.organization_id", str, allow_none=True)
    if org == "PIN_ME":
        raise ProfileError("buffer.organization_id: PIN_ME is a placeholder; pin the real organisation id or use null")
    if org is not None and not re.fullmatch(r"[A-Za-z0-9_-]+", org):
        raise ProfileError("buffer.organization_id: must be an id or null")
    chans = _req(p, "buffer.channels", list)
    if not chans:
        raise ProfileError("buffer.channels: must list at least one channel")
    seen = set()
    for i, c in enumerate(chans):
        if not isinstance(c, dict) or c.get("service") not in SERVICES:
            raise ProfileError(f"buffer.channels[{i}].service: must be one of {sorted(SERVICES)}")
        if c["service"] in seen:
            raise ProfileError(f"buffer.channels[{i}].service: {c['service']} listed twice")
        seen.add(c["service"])
        if not isinstance(c.get("requires_image", False), bool):
            raise ProfileError(f"buffer.channels[{i}].requires_image: must be true/false")
    if not re.fullmatch(r"([01]\d|2[0-3]):[0-5]\d", _req(p, "buffer.slots.time", str)):
        raise ProfileError("buffer.slots.time: must be HH:MM")
    if _req(p, "buffer.slots.extract_1_days_after_go_live", int) < 1:
        raise ProfileError("buffer.slots.extract_1_days_after_go_live: must be >= 1")
    if not 1 <= _req(p, "buffer.slots.extract_2_weekday", int) <= 7:
        raise ProfileError("buffer.slots.extract_2_weekday: must be an ISO weekday 1-7")
    try:
        re.compile(p["cta"]["text_pattern"])
    except re.error as e:
        raise ProfileError(f"cta.text_pattern: not a valid regex ({e})")
    if "path" in p["cta"] and not re.fullmatch(r"/\S*", str(p["cta"]["path"])):
        raise ProfileError("cta.path: must be an internal path starting with /")
    words = _req(p, "alt_text.banned_words", list)
    if not words or not all(isinstance(w, str) and w.strip() for w in words):
        raise ProfileError("alt_text.banned_words: must be a non-empty list of words")
    _req(p, "photos.drive_folder_id", str, allow_none=True)
    policy = _req(p, "photos.stock_policy", str)
    if policy not in STOCK_POLICIES:
        raise ProfileError(f"photos.stock_policy: must be one of {sorted(STOCK_POLICIES)}")
    if policy == "unsplash-fallback":
        share = _req(p, "photos.stock_max_quarter_share", (int, float))
        if not 0 <= share <= 1:
            raise ProfileError("photos.stock_max_quarter_share: must be 0-1")
        for k in ("own_photo_service_post", "own_photo_other_post", "stock"):
            if not 0 <= _req(p, f"photos.relevance.{k}", (int, float)) <= 1:
                raise ProfileError(f"photos.relevance.{k}: must be 0-1")
    links = _req(p, "service_links", list)
    if not links or not all(isinstance(x, str) and x.startswith("/") for x in links):
        raise ProfileError("service_links: must be a non-empty list of internal paths")
    if _req(p, "held_review_posts", int) < 0:
        raise ProfileError("held_review_posts: must be >= 0")
    if "ai_tells" in p:  # optional overrides for check.mjs --ai-tells (A1 word list); ai-tells.mjs aiTellsOptions mirrors this check
        at = p["ai_tells"]
        if not isinstance(at, dict):
            raise ProfileError("ai_tells: must be a mapping")
        for k in ("extra_banned_words", "allow_words"):
            if k in at and not (isinstance(at[k], list) and all(isinstance(w, str) and w.strip() for w in at[k])):
                raise ProfileError(f"ai_tells.{k}: must be a list of non-empty strings")
    if "writer_override" in p:  # optional: route the next N posts of this brand to another writer agent
        wo = p["writer_override"]
        if not isinstance(wo, dict):
            raise ProfileError("writer_override: must be a mapping")
        agent = _req(p, "writer_override.agent", str)
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", agent) or not (ENGINE.parent.parent / "agents" / f"{agent}.md").is_file():
            raise ProfileError(f"writer_override.agent: no agent definition agents/{agent}.md")
        if _req(p, "writer_override.posts", int) < 0:
            raise ProfileError("writer_override.posts: must be >= 0")
        since = str(_get(p, "writer_override.since"))  # YAML may parse an unquoted date
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", since):
            raise ProfileError("writer_override.since: must be a YYYY-MM-DD date")
        wo["since"] = since
    return p


def posts_written_since(p, since):
    """This brand's posts written on or after `since` (cadence local date): daily run-log lines with a slug and a
    result in WRITTEN_RESULTS. A missing run log counts 0. The run log is the engine's own per-brand record."""
    f = p["derived"]["run_log_path"]
    n = 0
    try:
        with open(f, errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return 0
    for l in lines:
        try:
            d = json.loads(l)
        except Exception:
            continue
        if not isinstance(d, dict) or d.get("brand", p["derived"]["default_brand"]) != p["brand"]:
            continue
        if (d.get("run") == "daily" and d.get("slug") and d.get("result") in WRITTEN_RESULTS
                and str(d.get("date", "")) >= since):
            n += 1
    return n


def writer(p):
    """(agent, posts left on the override). The override counts down from the run log, so the profile never changes
    at run time and the brand falls back to blog-writer by itself once `posts` posts were written since `since`."""
    wo = p.get("writer_override")
    if not wo:
        return DEFAULT_WRITER, 0
    left = max(0, wo["posts"] - posts_written_since(p, wo["since"]))
    return (wo["agent"], left) if left > 0 else (DEFAULT_WRITER, 0)


def expand(p):
    for keys in PATH_KEYS:
        cur = p
        for k in keys[:-1]:
            cur = cur[k]
        cur[keys[-1]] = os.path.expanduser(cur[keys[-1]])
    tz = p["timezones"]
    sh, sm = p["buffer"]["slots"]["time"].split(":")
    images_url_path = "/" + re.sub(r"^public/", "", p["site"]["images_dir"].strip("/"))
    p["derived"] = {
        "blog_url": p["domain"] + (p["blog_path"] if p["blog_path"] != "/" else ""),
        "sitemap_url": p["domain"] + "/sitemap.xml",
        "images_url_path": images_url_path,
        "run_log_path": os.path.join(p["state"]["dir"], p["state"]["run_log"]),
        "social_state_path": os.path.join(p["state"]["dir"], p["state"]["social"]),
        "cadence_label": tz["cadence"].rsplit("/", 1)[-1].replace("_", " "),
        "post_date_label": tz["post_date"].rsplit("/", 1)[-1].replace("_", " "),
        "social_label": tz["social"].rsplit("/", 1)[-1].replace("_", " "),
        "cadence_weekday_name": WEEKDAYS[p["cadence"]["weekday"] - 1],
        "cadence_hour": f"{p['cadence']['hour']:02d}",
        "slot_hour": int(sh),
        "slot_minute": int(sm),
        "extract_2_weekday_name": WEEKDAYS[p["buffer"]["slots"]["extract_2_weekday"] - 1],
        "default_brand": default_brand(),
    }
    return p


def load(brand=None):
    """Validated, ~-expanded profile dict (with "derived"). Raises ProfileError naming the field."""
    brand = brand or default_brand()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", brand):
        raise ProfileError(f"brand name {brand!r} is not a profile directory name")
    f = profiles_dir() / brand / "profile.yml"
    if not f.is_file():
        raise ProfileError(f"no profile at {f}")
    try:
        p = yaml.safe_load(f.read_text())
    except yaml.YAMLError as e:
        raise ProfileError(f"profile.yml does not parse: {e}")
    return expand(validate(p, brand))


def render(p, template_text):
    """Strip the frontmatter, fill {{placeholders}}; raises ProfileError on an unknown or leftover placeholder."""
    body = re.sub(r"\A---\n.*?\n---\n", "", template_text, count=1, flags=re.S)
    values = placeholders(p)

    def fill(m):
        key = m.group(1)
        if key not in values:
            raise ProfileError(f"template placeholder {{{{{key}}}}} has no profile value")
        return str(values[key])

    out = re.sub(r"\{\{\s*([a-z0-9_]+)\s*\}\}", fill, body)
    if "{{" in out or "}}" in out:
        raise ProfileError("template still holds {{ or }} after rendering")
    return out


def placeholders(p):
    d = p["derived"]
    home = os.path.expanduser("~")

    def tilde(path):  # show paths the way the prompt always did (~/...)
        return "~" + path[len(home):] if path == home or path.startswith(home + "/") else path

    return {
        "brand": p["brand"],
        "display_name": p["display_name"],
        "site_repo": p["site"]["repo"],
        "site_repo_name": p["site"]["repo"].split("/", 1)[1],
        "site_clone": tilde(p["site"]["clone"]),
        "posts_dir": p["site"]["posts_dir"],
        "images_dir": p["site"]["images_dir"],
        "run_log": tilde(d["run_log_path"]),
        "cadence_tz": p["timezones"]["cadence"],
        "cadence_label": d["cadence_label"],
        "cadence_weekday": p["cadence"]["weekday"],
        "cadence_weekday_name": d["cadence_weekday_name"],
        "cadence_hour": d["cadence_hour"],
        "min_days": p["cadence"]["min_days_between_posts"],
        "agents_dir": tilde(str(ENGINE.parent.parent / "agents")),
        "engine_dir": tilde(str(ENGINE)),
        "rules_file": tilde(str(profiles_dir() / p["brand"] / "rules.md")),
        "held_review_posts": p["held_review_posts"],
        "default_brand": d["default_brand"],
        "writer_agent": writer(p)[0],
        "default_writer": DEFAULT_WRITER,
    }


def shell(p):
    d = p["derived"]
    vals = {
        "P_BRAND": p["brand"], "P_ENABLED": "1" if p["enabled"] else "0",
        "P_SITE": p["site"]["clone"], "P_POSTS_DIR": p["site"]["posts_dir"],
        "P_RUNLOG": d["run_log_path"], "P_LOGS_DIR": p["logs"]["dir"], "P_ENGINE_DIR": p["content_engine_dir"],
        "P_CAD_TZ": p["timezones"]["cadence"], "P_CAD_LABEL": d["cadence_label"],
        "P_WEEKDAY": str(p["cadence"]["weekday"]), "P_WEEKDAY_NAME": d["cadence_weekday_name"],
        "P_HOUR": d["cadence_hour"], "P_CUT": str(p["cadence"]["min_days_between_posts"]),
        "P_BLOG_URL": d["blog_url"], "P_HELD_REVIEW": str(p["held_review_posts"]),
        "P_DEFAULT_BRAND": d["default_brand"], "P_WRITER": writer(p)[0],
    }
    return "".join(f"{k}={shlex.quote(v)}\n" for k, v in vals.items())


def fail(brand, msg):
    text = f"profile {brand or '(default)'}: {msg}"
    print(text, file=sys.stderr)
    try:
        sys.path.insert(0, str(ENGINE))
        import report_error
        report_error.report(route="profile.py", brand=brand or "unknown", message=text)
    except Exception as e:  # reporting must never hide the validation failure
        print(f"(error report failed: {type(e).__name__})", file=sys.stderr)
    return 2


def main(argv):
    args = list(argv)
    if "--list" in args:
        print("\n".join(list_brands()))
        return 0
    if "--default" in args:
        try:
            print(default_brand())
        except ProfileError as e:
            return fail(None, str(e))
        return 0
    if "--list-enabled" in args:
        rc = 0
        for b in list_brands():
            try:
                if load(b)["enabled"]:
                    print(b)
            except ProfileError as e:
                fail(b, str(e))
                rc = 3
        return rc
    render_file = None
    if "--render" in args:
        i = args.index("--render")
        if i + 1 >= len(args):
            print("usage: profile.py [<brand>] --render <template>", file=sys.stderr)
            return 2
        render_file = args[i + 1]
        del args[i:i + 2]
    as_shell = "--shell" in args
    as_writer = "--writer" in args
    args = [a for a in args if a not in ("--shell", "--writer")]
    if any(a.startswith("--") for a in args) or len(args) > 1:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    brand = args[0] if args else None
    try:
        p = load(brand)
        if render_file:
            sys.stdout.write(render(p, Path(render_file).read_text()))
        elif as_shell:
            sys.stdout.write(shell(p))
        elif as_writer:
            agent, left = writer(p)
            print(f"{agent} {left}")
        else:
            print(json.dumps(p, indent=2, ensure_ascii=False))
    except ProfileError as e:
        return fail(brand, str(e))
    except OSError as e:
        return fail(brand, f"{type(e).__name__}: {e}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
