#!/usr/bin/env python3
"""Report one content-engine error: a Sentry event, plus one Slack line (rate-limited). Never fails the caller.

Usage: report_error.py --route <script> --brand <brand> --message <text>
   or: import report_error; report_error.report(route=..., brand=..., message=...)

Sentry: sent when SENTRY_DSN is set (environment, else ~/.claude/pipeline/config.local.sh), as an envelope POST with
stdlib urllib (no SDK). Tags: release = the claude-agents commit SHA (git rev-parse HEAD of this checkout),
environment = ci when $CI or $GITHUB_ACTIONS is set, else vm; route = the script; brand = the profile. Release and
environment are also the event's own fields.
Slack: one line to SLACK_ENGINEERING_CHANNEL with SLACK_BOT_TOKEN (the pipeline's existing bot, same config file), at
most one message per brand+route per hour (stamp files under ~/.cache/content-engine/alerts/).
Scrubbing: the message goes through blog_social_scheduler.scrub() (the live Buffer token, when loaded) and then
loses bearer headers, GitHub/Slack/Sentry token shapes, long opaque tokens, DSN keys and email addresses.
Test hook: REPORT_ERROR_SINK=<file> appends {"event": ..., "slack": <text or null>} as one JSON line instead of
any network call.
"""
import json, os, re, subprocess, sys, time, urllib.request, uuid
from datetime import datetime, timezone
from pathlib import Path

ENGINE = Path(__file__).resolve().parent
RATE_SECONDS = 3600
_PATTERNS = [
    (re.compile(r"(?i)(authorization:\s*)?bearer\s+[A-Za-z0-9._~+/=-]+"), "Bearer <token>"),
    (re.compile(r"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"), "<token>"),
    (re.compile(r"\bxox[abposr]-[A-Za-z0-9-]{10,}\b"), "<token>"),
    (re.compile(r"(https?://)[^@\s/]+@"), r"\1<key>@"),
    (re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"), "<email>"),
    # long opaque tokens (the Buffer token is 43 word characters); hyphenated slugs are kept
    (re.compile(r"(?<![A-Za-z0-9_-])(?=\w*[0-9])(?=\w*[A-Za-z])\w{32,}(?![A-Za-z0-9_-])"), "<token>"),
]


def scrub(text):
    text = str(text)
    try:
        sys.path.insert(0, str(ENGINE))
        import blog_social_scheduler
        text = blog_social_scheduler.scrub(text)
    except Exception:
        pass
    for rx, sub in _PATTERNS:
        text = rx.sub(sub, text)
    return text


def _config():
    keys = ("SENTRY_DSN", "SLACK_BOT_TOKEN", "SLACK_ENGINEERING_CHANNEL")
    vals = {k: os.environ.get(k, "") for k in keys}
    cfg = Path.home() / ".claude/pipeline/config.local.sh"
    if cfg.is_file() and not all(vals.values()):
        try:
            out = subprocess.run(["bash", "-c", '. "$1" >/dev/null 2>&1; printf "%s\\0%s\\0%s\\0" '
                                  '"${SENTRY_DSN:-}" "${SLACK_BOT_TOKEN:-}" "${SLACK_ENGINEERING_CHANNEL:-}"', "_", str(cfg)],
                                 capture_output=True, text=True, timeout=10, env={"HOME": str(Path.home()), "PATH": "/usr/bin:/bin"}).stdout
            for k, v in zip(keys, out.split("\0")):
                vals[k] = vals[k] or v
        except Exception:
            pass
    return vals


def _release():
    try:
        r = subprocess.run(["git", "-C", str(ENGINE), "rev-parse", "HEAD"], capture_output=True, text=True, timeout=10)
        return r.stdout.strip() or "unknown"
    except Exception:
        return "unknown"


def _environment():
    return "ci" if os.environ.get("CI") or os.environ.get("GITHUB_ACTIONS") else "vm"


def build_event(route, brand, message):
    release, env = _release(), _environment()
    return {
        "event_id": uuid.uuid4().hex,
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "level": "error",
        "platform": "python",
        "logger": "content-engine",
        "message": {"formatted": scrub(message)[:2000]},
        "release": release,
        "environment": env,
        "tags": {"release": release, "environment": env, "route": route, "brand": brand},
    }


def _slack_allowed(brand, route):
    d = Path.home() / ".cache/content-engine/alerts"
    stamp = d / re.sub(r"[^A-Za-z0-9_.-]", "_", f"{brand}--{route}")
    try:
        if stamp.exists() and time.time() - stamp.stat().st_mtime < RATE_SECONDS:
            return False
        d.mkdir(parents=True, exist_ok=True)
        stamp.write_text(str(int(time.time())))
    except OSError:
        pass
    return True


def _send_sentry(dsn, event):
    m = re.fullmatch(r"(https?)://([^@:/]+)@([^/]+)/(\d+)/?", dsn or "")
    if not m:
        return
    proto, key, host, project = m.groups()
    header = json.dumps({"event_id": event["event_id"], "sent_at": event["timestamp"]})
    body = "\n".join([header, json.dumps({"type": "event"}), json.dumps(event)]).encode()
    req = urllib.request.Request(f"{proto}://{host}/api/{project}/envelope/", body, {
        "Content-Type": "application/x-sentry-envelope",
        "X-Sentry-Auth": f"Sentry sentry_version=7, sentry_key={key}, sentry_client=content-engine/1"})
    urllib.request.urlopen(req, timeout=10).read()


def _send_slack(token, channel, text):
    req = urllib.request.Request("https://slack.com/api/chat.postMessage",
                                 json.dumps({"channel": channel, "text": text, "unfurl_links": False}).encode(),
                                 {"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=10).read()


def report(route, brand, message):
    """Capture one error. Returns the event dict (for tests); never raises."""
    try:
        event = build_event(route, brand, message)
        slack = None
        if _slack_allowed(brand, route):
            slack = f":warning: content engine [{brand}] {route}: {event['message']['formatted'][:300]} (release {event['release'][:10]})"
        sink = os.environ.get("REPORT_ERROR_SINK")
        if sink:
            with open(sink, "a") as f:
                f.write(json.dumps({"event": event, "slack": slack}) + "\n")
            return event
        cfg = _config()
        try:
            _send_sentry(cfg["SENTRY_DSN"], event)
        except Exception:
            pass
        if slack and cfg["SLACK_BOT_TOKEN"] and cfg["SLACK_ENGINEERING_CHANNEL"]:
            try:
                _send_slack(cfg["SLACK_BOT_TOKEN"], cfg["SLACK_ENGINEERING_CHANNEL"], slack)
            except Exception:
                pass
        return event
    except Exception:
        return None


def main(argv):
    args = {}
    it = iter(argv)
    for a in it:
        if a in ("--route", "--brand", "--message"):
            args[a[2:]] = next(it, "")
    if not args.get("route") or not args.get("message"):
        print("usage: report_error.py --route <script> --brand <brand> --message <text>", file=sys.stderr)
        return 2
    report(args["route"], args.get("brand") or "unknown", args["message"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
