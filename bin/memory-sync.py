#!/usr/bin/env python3
"""Memory sync between the Mac and the Clog VM (docs/host-sync.md).

  memory-sync.py [--dry-run] [--conf PATH]

Syncs every ~/.claude/projects/<dir>/memory/ folder through ONE private git remote. The storage backend is a single
config value, MEMORY_REMOTE, in ~/.claude/pipeline/memory-sync.conf (not tracked). Unset = this tool does nothing and
reports "not configured". Choosing where private memory lives and who can read it is JP's call.

Rules (nothing is ever deleted, on either side):
  * Project dirs are keyed logically so different paths meet: the home project is `home`; a project whose encoded path
    ends in a manifest repo's mac/vm path is `repo-<name>`; anything else keeps its name with the home prefix normalised.
  * 3-way merge per file against the hash recorded at the last sync (memory-sync.state.json):
      only local changed -> push local; only store changed -> take store; both changed -> the store copy wins and the
      local copy is kept next to it as <name>.conflict-<host>-<date>.md (no content lost). MEMORY.md is line-unioned.
  * A file that looks like it holds a credential is NEVER pushed (names reported, values never printed).
  * A file missing locally is always restored from the store, also when the project's whole memory/ folder is gone. A
    store project with no matching project on this host is named in the output and left alone (no folder is invented).
  * An error on one file skips only that file; the run then exits non-zero and does not write memory-sync.last-ok.
Errors are sent to Sentry when SENTRY_DSN is set in the same conf file: exception type, project key and host only.
"""
import argparse, hashlib, json, os, re, shutil, subprocess, sys, time, urllib.request, uuid

HOME = os.path.expanduser("~")
HOST = os.environ.get("HOST_ID") or ("mac" if sys.platform == "darwin" else "vm")
PIPE_CFG = os.path.join(HOME, ".claude", "pipeline")
SECRET_RES = [re.compile(p) for p in (
    r"xox[abprs]-[0-9A-Za-z-]{10,}", r"gh[pousr]_[0-9A-Za-z]{20,}", r"github_pat_[0-9A-Za-z_]{20,}", r"sk-[A-Za-z0-9_-]{20,}",
    r"sbp_[0-9a-f]{20,}", r"eyJ[A-Za-z0-9_-]{15,}\.[A-Za-z0-9_-]{10,}\.", r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    r"(?i)\b[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|API_?KEY|SERVICE_ROLE_KEY|PAT)\b\s*[=:]\s*['\"]?[A-Za-z0-9_\-./+=]{24,}",
    r"AKIA[0-9A-Z]{16}", r"ph[xcs]_[A-Za-z0-9]{20,}", r"(?i)(?:key|token|secret|password)[\w ]{0,20}[=:]\s*['\"`]?[A-Za-z0-9_\-]{32,}",
)]


def sh(*a, cwd=None, check=False):
    r = subprocess.run(a, cwd=cwd, capture_output=True, text=True)
    if check and r.returncode:
        raise RuntimeError(f"{' '.join(a[:3])} failed: {(r.stderr or r.stdout).strip()[:200]}")
    return r


def sha(b):
    return hashlib.sha256(b).hexdigest()


def load_conf(path):
    conf = {"MEMORY_REMOTE": "", "SENTRY_DSN": "", "MEMORY_STORE": os.path.join(HOME, ".claude", "memory-store")}
    if os.path.exists(path):
        for m in re.finditer(r'^([A-Z_]+)=["\']?([^"\'\n]*)', open(path).read(), re.M):
            conf[m.group(1)] = os.path.expandvars(os.path.expanduser(m.group(2).strip())) if m.group(1) == "MEMORY_STORE" else m.group(2).strip()
    return conf


def project_keys(store_keys=()):
    """encoded project dir name -> logical key, for dirs that have a memory/ folder with files, plus, for each store key
    none of those covers, the project dir it belongs to on this host. Only home may be created: for anything else the dir
    must already exist, because Claude Code's folder naming cannot be reproduced reliably from a path."""
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    man = json.load(open(os.path.join(root, "infra", "host-manifest.json")))
    enc = lambda p: os.path.expanduser(p).replace("/", "-").replace(".", "-")
    home_enc = enc(HOME)
    repo_enc = {}
    for r in man["repos"]:
        for h in ("mac", "vm"):
            if r.get(h):
                # paths from either host: normalise "~" to this host's home so encoded names compare
                repo_enc[r[h].replace("~", "HOME")] = r["name"]
    here = {"repo-" + r["name"]: r[HOST] for r in man["repos"] if r.get(HOST)}   # where each repo lives on this host

    def key_of(d):
        if d == home_enc:
            return "home"
        if not d.startswith(home_enc + "-"):
            return "other-" + d
        rest = d[len(home_enc) + 1:]
        for rp, name in repo_enc.items():
            if rest == rp.replace("HOME/", "").replace("/", "-").replace(".", "-"):
                return "repo-" + name
        return "path-" + rest

    pdir = os.path.join(HOME, ".claude", "projects")
    dirs = sorted(d for d in os.listdir(pdir) if os.path.isdir(os.path.join(pdir, d))) if os.path.isdir(pdir) else []
    out = {}
    for d in dirs:
        mem = os.path.join(pdir, d, "memory")
        if os.path.isdir(mem) and os.listdir(mem):
            out[d] = key_of(d)
    for key in store_keys:
        if key in out.values():
            continue
        matches = [d for d in dirs if key_of(d) == key]
        if key == "home":
            matches = [home_enc]
        elif key in here and enc(here[key]) in matches:    # several folders map to this repo: this host's path wins
            matches = [enc(here[key])]
        if matches:
            out[matches[0]] = key
    return out


def secret_hit(data):
    if data is None:
        return False
    t = data.decode("utf-8", "ignore")
    return any(r.search(t) for r in SECRET_RES)


def union_lines(a, b):
    seen, out = set(), []
    for line in (a.decode("utf-8", "ignore") + "\n" + b.decode("utf-8", "ignore")).splitlines():
        k = line.strip()
        if k and k in seen:
            continue
        if k:
            seen.add(k)
        out.append(line)
    return ("\n".join(out).rstrip() + "\n").encode()


def write_atomic(path, data):
    """Write aside then rename, so a failed write (disk full) never leaves a truncated file that the next run would push."""
    path = os.path.realpath(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp-{os.getpid()}"
    try:
        with open(tmp, "wb") as f:
            f.write(data)
        if os.path.isfile(path):
            shutil.copymode(path, tmp)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def conflict_name(rel, data, folders, stamp):
    """First conflict-copy name for `rel` that overwrites no different content in any of `folders`."""
    stem = re.sub(r"\.md$", "", rel) + f".conflict-{HOST}-{stamp}"
    name, n = stem + ".md", 1
    while any(os.path.exists(p) and open(p, "rb").read() != data for p in (os.path.join(f, name) for f in folders)):
        n += 1
        name = f"{stem}-{n}.md"
    return name


def capture(dsn, exc, key=None):
    """Send one error to Sentry; no-op without a DSN, never raises. The exception TYPE, project key and host only: the
    message and traceback are left out because they name files."""
    if not dsn:
        return
    try:
        m = re.fullmatch(r"(https?)://([^@:/]+)(?::[^@/]*)?@([^/]+)/(\d+)/?", dsn)
        if not m:
            print("memory-sync: SENTRY_DSN is not a valid DSN - error not reported"); return
        proto, public_key, host, project = m.groups()
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        release = sh("git", "-C", root, "rev-parse", "HEAD").stdout.strip() or "unknown"
        tags = {"release": release, "environment": HOST, "route": "memory-sync"}
        if key:
            tags["project"] = key
        event = {"event_id": uuid.uuid4().hex, "timestamp": time.strftime("%FT%TZ", time.gmtime()), "level": "error",
                 "platform": "python", "release": release, "environment": HOST, "tags": tags,
                 "exception": {"values": [{"type": type(exc).__name__}]}}
        body = "\n".join(json.dumps(x) for x in ({"event_id": event["event_id"]}, {"type": "event"}, event)).encode()
        req = urllib.request.Request(f"{proto}://{host}/api/{project}/envelope/", body, {
            "Content-Type": "application/x-sentry-envelope",
            "X-Sentry-Auth": f"Sentry sentry_version=7, sentry_key={public_key}, sentry_client=memory-sync/1"})
        urllib.request.urlopen(req, timeout=5).read()
    except Exception as e:
        print(f"memory-sync: could not report the error: {type(e).__name__}")


def main():
    ap = argparse.ArgumentParser(); ap.add_argument("--dry-run", action="store_true"); ap.add_argument("--conf")
    a = ap.parse_args()
    conf = load_conf(a.conf or os.path.join(PIPE_CFG, "memory-sync.conf"))
    try:
        return sync(a, conf)
    except Exception as e:
        capture(conf["SENTRY_DSN"], e)
        raise


def sync(a, conf):
    if not conf["MEMORY_REMOTE"]:
        print("memory-sync: not configured (MEMORY_REMOTE unset) - nothing done"); return 0
    store = conf["MEMORY_STORE"]
    if not os.path.isdir(os.path.join(store, ".git")):
        r = sh("git", "clone", "-q", conf["MEMORY_REMOTE"], store)
        if r.returncode:
            print("memory-sync: cannot clone the store: " + r.stderr.strip()[:200]); return 1
    sh("git", "config", "user.email", "memory-sync@" + HOST, cwd=store); sh("git", "config", "user.name", "memory-sync " + HOST, cwd=store)
    branch = (sh("git", "symbolic-ref", "--short", "-q", "HEAD", cwd=store).stdout.strip() or "main")
    if sh("git", "ls-remote", "--heads", "origin", cwd=store).stdout.strip():
        r = sh("git", "pull", "-q", "--rebase", "origin", branch, cwd=store)
        if r.returncode:
            sh("git", "rebase", "--abort", cwd=store); print("memory-sync: store pull failed: " + r.stderr.strip()[:200]); return 1
    st_path = os.path.join(PIPE_CFG, "memory-sync.state.json")
    state = json.load(open(st_path)) if os.path.exists(st_path) else {}
    stamp = time.strftime("%Y%m%d")
    blocked, pushed, pulled, conflicts, errors = [], 0, 0, 0, 0
    sroot = os.path.join(store, "memory")
    store_keys = [k for k in (sorted(os.listdir(sroot)) if os.path.isdir(sroot) else [])
                  if any(fs for _, _, fs in os.walk(os.path.join(sroot, k)))]
    projects = project_keys(store_keys)
    for d, key in projects.items():
        lmem = os.path.join(HOME, ".claude", "projects", d, "memory")
        smem = os.path.join(store, "memory", key)
        rels = set()
        for base in (lmem, smem):
            for dp, _, fs in os.walk(base):
                for f in fs:
                    rels.add(os.path.relpath(os.path.join(dp, f), base))
        for rel in sorted(rels):
            lp, sp = os.path.join(lmem, rel), os.path.join(smem, rel)
            sk = f"{key}/{rel}"
            try:
                lb = open(lp, "rb").read() if os.path.isfile(lp) else None
                sb = open(sp, "rb").read() if os.path.isfile(sp) else None
                lh, sh_ = (sha(lb) if lb is not None else None), (sha(sb) if sb is not None else None)
                base = state.get(sk)
                if lh == sh_:
                    state[sk] = lh; continue
                def put(path, data):
                    if not a.dry_run: write_atomic(path, data)
                if lb is None:                                          # missing locally: always restore
                    put(lp, sb); pulled += 1; state[sk] = sh_
                elif sb is None or (lh != base and sh_ == base):        # local-only change: push
                    if secret_hit(lb):
                        blocked.append(sk); continue
                    put(sp, lb); pushed += 1; state[sk] = lh
                elif sh_ != base and lh == base:                        # store-only change: take
                    put(lp, sb); pulled += 1; state[sk] = sh_
                else:                                                   # both changed
                    if rel == "MEMORY.md":
                        if secret_hit(lb): blocked.append(sk); continue
                        merged = union_lines(sb, lb); put(sp, merged); put(lp, merged); state[sk] = sha(merged)
                    else:
                        if secret_hit(lb): blocked.append(sk); continue
                        cname = conflict_name(rel, lb, (smem, lmem), stamp)
                        put(os.path.join(smem, cname), lb); put(os.path.join(lmem, cname), lb)
                        put(lp, sb); state[sk] = sh_; conflicts += 1
            except Exception as e:                                      # skip this file only; its state is not advanced
                errors += 1
                print(f"memory-sync: error on {sk}: {type(e).__name__}")
                capture(conf["SENTRY_DSN"], e, key)
    if not a.dry_run:
        os.makedirs(PIPE_CFG, exist_ok=True); json.dump(state, open(st_path, "w"), indent=0)
        sh("git", "add", "-A", "--ignore-errors", cwd=store)   # one unreadable file must not hold back the rest
        if sh("git", "status", "--porcelain", cwd=store).stdout.strip():
            sh("git", "commit", "-q", "-m", f"memory sync from {HOST}", cwd=store)
        for _ in range(2):
            r = sh("git", "push", "-q", "origin", f"HEAD:{branch}", cwd=store)
            if r.returncode == 0:
                break
            sh("git", "pull", "-q", "--rebase", "origin", branch, cwd=store)
        else:
            print("memory-sync: push failed: " + r.stderr.strip()[:200]); return 1
        if not errors:                                      # stays stale so host-drift's memory:stale alert fires
            open(os.path.join(PIPE_CFG, "memory-sync.last-ok"), "w").write(time.strftime("%FT%TZ", time.gmtime()))
    print(f"memory-sync: pushed {pushed}, pulled {pulled}, conflicts kept {conflicts}, blocked-as-secret {len(blocked)}")
    for b in blocked:
        print("  NOT PUSHED (looks like a credential, scrub it): " + b)
    unmapped = [k for k in store_keys if k not in projects.values()]
    if unmapped:
        print("memory-sync: not restored, no matching project on this host: " + ", ".join(unmapped))
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
