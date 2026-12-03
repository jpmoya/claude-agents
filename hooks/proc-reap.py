#!/usr/bin/env python3
"""proc-reap.py: end the process trees an agent left behind (claude-agents#897).

Incident 2026-12-03 (VM): ~25 full `vitest run` trees, up to 5 h old, most reparented to PID 1, load ~99 on 8 cores,
CI `npm ci` OOM-killed. A tool shell that dies (Claude Code timeout, or the old limit-shells.sh age kill) takes only
itself down: the `npm test | tail` pipeline under it has its own process group and lives on under PID 1. A finished
`claude -p` stage also stayed alive, waiting forever on a hung background test run.

Every process an agent starts inherits its session's CLAUDE_CODE_SESSION_ID (pipeline stages also PIPELINE_AGENT),
and that survives setsid and reparenting. Three modes use it:

  --session <id>   stage-run.sh, after the stage's claude exited: end every process tree still carrying that session
                   id (what the stage's tool calls started: orphaned test runs, background jobs, dev servers). The id is
                   the uuid stage-run.sh itself gave the stage, so nothing outside that stage can match. The stage's MCP
                   servers do not carry it (they inherit the launching orchestrator's id); they exit on their own when the
                   CLI closes their stdin, and the sweep catches any left once that session is over.
  --sweep          supervisor tick backstop for orphan trees (root reparented to PID 1 / the user's systemd) started by a
                   pipeline stage (PIPELINE_AGENT in the env): ends any such tree once its session is over (no claude CLI
                   runs it; --dead-min-age), and a test/build runner tree once --min-age old or its working directory
                   (a removed worktree) is gone. Other pipeline orphans are listed in --report, never killed.
  --guard          limit-shells.sh, before a pipeline session's Bash call that runs a test suite: one test run per
                   session. The session's earlier run whose tool call is gone (no claude ancestor) is ended; one that
                   is still attached to the session (a background task) blocks the new call (exit 10; limit-shells.sh
                   maps only that code to its own exit 2, so a usage error here can never refuse a command).

Never touched, in every mode: another user's processes, this process and its ancestors, any tree with a claude CLI in
it (a live stage, stage-run.sh, an orchestrator wrapper, an interactive session), pids in --pid-dir/*.pid, the
pipeline's own scripts (~/.claude/skills|hooks), and anything with a CI runner environment (GITHUB_ACTIONS, RUNNER_*).
--sweep and --guard only act on pipeline sessions (PIPELINE_AGENT set), so interactive sessions are never affected.

Linux reads /proc; macOS reads `ps` plus sysctl(KERN_PROCARGS2) for the environment (Apple platform binaries such as
/bin/sh, tail and sleep hide theirs; the node/npm/vitest processes that matter do not). --table <json> replaces the
live process table (tests); --dry-run prints what would be ended without signalling anything. Exit 3: the cleanup itself
failed or ran past --time-limit (callers alert); --guard fails open (exit 0) on any error or timeout.
"""
import argparse
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time

CLAUDE_RE = re.compile(r'(^|[\s/])claude(\.exe)?(\s|$)|/ccd-cli/')
TOOLING_RE = re.compile(r'/\.claude/(skills|hooks)/|/claude-agents/(skills|hooks|bin)/')
HEAVY_RE = re.compile(
    r'(^|[\s/])(vitest|jest|pytest|playwright)(\.m?js|\.cjs)?(\s|$)'
    r'|(^|[\s/])(npm|pnpm|yarn|bun)(\s+run)?\s+(test|build)([\s:]|$)'
    r'|(^|[\s/])(npm|pnpm)\s+exec\s+(vitest|jest|playwright)(\s|$)'
    r'|(^|[\s/])next\s+build(\s|$)'
)
SYSTEMD_USER_RE = re.compile(r'(^|/)systemd --user(\s|$)')
CI_ENV_KEYS = ('GITHUB_ACTIONS', 'RUNNER_TRACKING_ID', 'RUNNER_NAME', 'ACTIONS_RUNNER_HOOK_JOB_STARTED')
TEST_RUNNERS = ('vitest', 'jest', 'pytest')
WRAPPERS = ('env', 'time', 'nice', 'nohup', 'command', 'exec', 'caffeinate')
GUARD_BLOCKED = 10  # --guard: refuse the command (limit-shells.sh turns this, and only this, into the hook's exit 2)


class TimeLimit(Exception):
    pass


def _time_limit(secs):
    def _raise(signum, frame):
        raise TimeLimit('ran past %ss' % secs)
    if secs and secs > 0 and hasattr(signal, 'SIGALRM'):
        signal.signal(signal.SIGALRM, _raise)
        signal.alarm(int(secs))


class Proc(object):
    __slots__ = ('pid', 'ppid', 'uid', 'age', 'args', 'start', '_env', '_envread', 'cwd_deleted')

    def __init__(self, pid, ppid, uid, age, args, start=None, env=None, envread=False, cwd_deleted=None):
        self.pid, self.ppid, self.uid, self.age, self.args, self.start = pid, ppid, uid, age, args, start
        self._env, self._envread, self.cwd_deleted = env, envread, cwd_deleted


# ---- process table ---------------------------------------------------------------------------------------------
def _linux_env(pid):
    try:
        with open('/proc/%d/environ' % pid, 'rb') as fh:
            raw = fh.read()
    except OSError:
        return None
    env = {}
    for item in raw.split(b'\0'):
        if b'=' in item:
            k, v = item.split(b'=', 1)
            env[k.decode('utf-8', 'replace')] = v.decode('utf-8', 'replace')
    return env


def _mac_env(pid):
    try:
        import ctypes
        import ctypes.util
        libc = ctypes.CDLL(ctypes.util.find_library('c'), use_errno=True)
        mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
        size = ctypes.c_size_t(0)
        if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value < 8:
            return None
        buf = ctypes.create_string_buffer(size.value)
        if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0:
            return None
        raw = buf.raw[:size.value]
    except Exception:
        return None
    argc = int.from_bytes(raw[:4], sys.byteorder)
    parts = raw[4:].split(b'\0')
    i = 1  # skip the exec path
    while i < len(parts) and parts[i] == b'':
        i += 1
    i += argc  # skip argv
    env = {}
    for item in parts[i:]:
        if item == b'':
            if env:
                break
            continue
        if b'=' in item:
            k, v = item.split(b'=', 1)
            env[k.decode('utf-8', 'replace')] = v.decode('utf-8', 'replace')
    return env if env else None


def env_of(p):
    if not p._envread:
        p._envread = True
        p._env = _linux_env(p.pid) if sys.platform.startswith('linux') else _mac_env(p.pid)
    return p._env


def _etime_secs(e):
    days = 0
    if '-' in e:
        d, e = e.split('-', 1)
        days = int(d)
    parts = [int(x) for x in e.split(':')]
    while len(parts) < 3:
        parts.insert(0, 0)
    return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]


def load_live():
    table = {}
    if sys.platform.startswith('linux'):
        tck = os.sysconf('SC_CLK_TCK')
        with open('/proc/uptime') as fh:
            uptime = float(fh.read().split()[0])
        for d in os.listdir('/proc'):
            if not d.isdigit():
                continue
            pid = int(d)
            try:
                with open('/proc/%d/stat' % pid) as fh:
                    stat = fh.read()
                with open('/proc/%d/cmdline' % pid, 'rb') as fh:
                    cmd = fh.read().replace(b'\0', b' ').decode('utf-8', 'replace').strip()
                uid = os.stat('/proc/%d' % pid).st_uid
            except OSError:
                continue
            rest = stat[stat.rfind(')') + 2:].split()
            ppid, start = int(rest[1]), int(rest[19])
            table[pid] = Proc(pid, ppid, uid, int(uptime - start / float(tck)), cmd, start)
    else:
        out = subprocess.run(['ps', '-axww', '-o', 'pid=,ppid=,uid=,etime=,command='], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=30).stdout
        for line in out.splitlines():
            f = line.split(None, 4)
            if len(f) < 4:
                continue
            try:
                pid, ppid, uid, age = int(f[0]), int(f[1]), int(f[2]), _etime_secs(f[3])
            except ValueError:
                continue
            table[pid] = Proc(pid, ppid, uid, age, f[4] if len(f) > 4 else '')
    return table


def load_fixture(path):
    with open(path) as fh:
        rows = json.load(fh)
    me = os.getuid()
    table = {}
    for r in rows:
        env = r.get('env')
        table[int(r['pid'])] = Proc(int(r['pid']), int(r['ppid']), int(r.get('uid', me)), int(r.get('age', 0)),
                                    r.get('args', ''), None, env, True, bool(r.get('cwd_deleted', False)))
    return table


# ---- tree helpers --------------------------------------------------------------------------------------------------
def children_map(table):
    kids = {}
    for p in table.values():
        kids.setdefault(p.ppid, []).append(p.pid)
    return kids


def subtree(pid, kids):
    out, todo = [], [pid]
    while todo:
        q = todo.pop()
        if q in out:
            continue
        out.append(q)
        todo.extend(kids.get(q, []))
    return out


def ancestors(pid, table):
    out, seen = [], set()
    q = table[pid].ppid if pid in table else None
    while q and q in table and q not in seen:
        seen.add(q)
        out.append(q)
        q = table[q].ppid
    return out


def protected_pids(table, pid_dir):
    prot = set([os.getpid()])
    me = os.getpid()
    if me in table:
        prot.update(ancestors(me, table))
    else:  # fixture table: still never touch our real ancestry
        q = os.getppid()
        prot.add(q)
    if pid_dir:
        for f in glob.glob(os.path.join(pid_dir, '*.pid')):
            try:
                with open(f) as fh:
                    v = fh.read().strip()
                if v.isdigit():
                    prot.add(int(v))
            except OSError:
                pass
    return prot


def unit_blocker(unit, table, prot):
    """Why a tree must not be touched, or None."""
    me = os.getuid()
    for q in unit:
        p = table[q]
        if q in prot:
            return 'protected pid %d' % q
        if p.uid != me:
            return 'other user (pid %d)' % q
        if CLAUDE_RE.search(p.args):
            return 'claude process in tree (pid %d)' % q
        if TOOLING_RE.search(p.args):
            return 'pipeline tooling (pid %d)' % q
        env = env_of(p)
        if env and any(k in env for k in CI_ENV_KEYS):
            return 'CI runner job (pid %d)' % q
    return None


def heavy_in(unit, table):
    return any(HEAVY_RE.search(table[q].args) for q in unit)


def pipeline_in(unit, table):
    for q in unit:
        env = env_of(table[q])
        if env and env.get('PIPELINE_AGENT'):
            return True
    return False


def dedupe_roots(roots, table):
    rs = set(roots)
    return [r for r in roots if not any(a in rs for a in ancestors(r, table))]


# ---- killing -------------------------------------------------------------------------------------------------------
def _same_proc(p):
    if p.start is None or not sys.platform.startswith('linux'):
        return True
    try:
        with open('/proc/%d/stat' % p.pid) as fh:
            stat = fh.read()
        return int(stat[stat.rfind(')') + 2:].split()[19]) == p.start
    except (OSError, ValueError, IndexError):
        return False


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def end_trees(units, table, grace, dry):
    pids = []
    for u in units:
        pids.extend(q for q in u if q not in pids)
    if dry or not pids:
        return
    pids = [q for q in pids if _same_proc(table[q])]
    for q in pids:
        try:
            os.kill(q, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.time() + grace
    while time.time() < deadline and any(_alive(q) for q in pids):
        time.sleep(0.1)
    for q in pids:
        if _alive(q) and _same_proc(table[q]):
            try:
                os.kill(q, signal.SIGKILL)
            except OSError:
                pass


def log_line(path, text):
    if not path:
        return
    try:
        d = os.path.dirname(path)
        if d and not os.path.isdir(d):
            os.makedirs(d)
        with open(path, 'a') as fh:
            fh.write('%s proc-reap: %s\n' % (time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), text))
    except OSError:
        pass


def describe(root, unit, table):
    p = table[root]
    return 'pid=%d age=%ds procs=%d args=%s' % (root, p.age, len(unit), p.args[:160])


# ---- modes ---------------------------------------------------------------------------------------------------------
def mode_session(table, a):
    if not a.session:
        return []
    me, kids, prot = os.getuid(), children_map(table), protected_pids(table, a.pid_dir)
    cands = []
    for p in table.values():
        if p.uid != me or p.pid in prot:
            continue
        env = env_of(p)
        if env and env.get('CLAUDE_CODE_SESSION_ID') == a.session:
            cands.append(p.pid)
    cset = set(cands)
    roots = dedupe_roots([q for q in cands if table[q].ppid not in cset], table)
    picked = []
    for r in roots:
        unit = subtree(r, kids)
        why = unit_blocker(unit, table, prot)
        if why:
            log_line(a.log, 'session %s: kept %s (%s)' % (a.session, describe(r, unit, table), why))
            continue
        picked.append((r, unit))
    return picked


def cwd_deleted(p):
    if p.cwd_deleted is None:
        p.cwd_deleted = False
        if sys.platform.startswith('linux'):
            try:
                p.cwd_deleted = os.readlink('/proc/%d/cwd' % p.pid).endswith(' (deleted)')
            except OSError:
                pass
    return p.cwd_deleted


def session_of(unit, table):
    for q in unit:
        env = env_of(table[q])
        if env and env.get('CLAUDE_CODE_SESSION_ID'):
            return env['CLAUDE_CODE_SESSION_ID']
    return None


def live_sessions(table):
    """Session ids of running claude CLIs: their --session-id argument, and the id their direct children carry."""
    live, clis = set(), set()
    for p in table.values():
        if CLAUDE_RE.search(p.args):
            clis.add(p.pid)
            for m in re.finditer(r'--(?:session-id|resume)[ =]([0-9A-Za-z-]+)', p.args):
                live.add(m.group(1))
    for p in table.values():
        if p.ppid in clis:
            env = env_of(p)
            if env and env.get('CLAUDE_CODE_SESSION_ID'):
                live.add(env['CLAUDE_CODE_SESSION_ID'])
    return live


def mode_sweep(table, a):
    """Orphan trees (root reparented to PID 1 or the user's systemd) started by a pipeline stage are ended when
    (a) the session that started them is over (no claude CLI runs it any more) and they are --dead-min-age old, any kind
        of process (dev servers too), or
    (b) they run a test/build runner and are --min-age old, or their working directory was deleted (a removed worktree).
    The other pipeline orphans are listed in --report."""
    me, kids, prot = os.getuid(), children_map(table), protected_pids(table, a.pid_dir)
    reapers = set([1]) | set(q for q, p in table.items() if SYSTEMD_USER_RE.search(p.args))
    live = None
    picked, left = [], []
    for p in table.values():
        if p.uid != me or p.ppid not in reapers or p.pid in prot or p.pid in reapers:
            continue
        if p.age < min(a.min_age, a.dead_min_age):
            continue
        unit = subtree(p.pid, kids)
        if CLAUDE_RE.search(' '.join(table[q].args for q in unit)):
            continue  # a live stage, stage-run.sh, an orchestrator wrapper or an app session: cheapest exit first
        if not pipeline_in(unit, table):
            continue  # not started by a pipeline stage (an interactive session, an app, a daemon): never ours
        sid = session_of(unit, table)
        if a.restrict_session and sid != a.restrict_session:
            continue
        heavy = heavy_in(unit, table)
        if live is None:
            live = live_sessions(table)
        dead = sid is not None and sid not in live and p.age >= a.dead_min_age
        old_runner = heavy and (p.age >= a.min_age or cwd_deleted(p))
        if not (dead or old_runner):
            left.append(describe(p.pid, unit, table))
            continue
        why = unit_blocker(unit, table, prot)
        if why:
            log_line(a.log, 'sweep: kept %s (%s)' % (describe(p.pid, unit, table), why))
            continue
        picked.append((p.pid, unit))
    if a.report:
        try:
            with open(a.report, 'w') as fh:
                fh.write(''.join('%s\n' % s for s in left))
        except OSError:
            pass
    return picked


def is_test_command(cmd):
    """True when some simple command in <cmd> starts a test runner (npm test, npx vitest, pytest, ...)."""
    for seg in re.split(r'\$\(|[;&|()\n`{}]', cmd or ''):
        t = seg.strip().split()
        while t and (re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', t[0]) or t[0] in WRAPPERS or t[0] == 'timeout'
                     or re.match(r'^-', t[0]) or re.match(r'^[0-9.]+[smhd]?$', t[0])):
            t = t[1:]
        if not t:
            continue
        w0 = os.path.basename(t[0].strip('"\''))
        rest = [x for x in t[1:]]
        if w0 in TEST_RUNNERS:
            return True
        if w0 == 'playwright' and rest[:1] == ['test']:
            return True
        if re.match(r'^python[0-9.]*$', w0) and rest[:2] == ['-m', 'pytest']:
            return True
        if w0 in ('npx', 'bunx') or (w0 in ('npm', 'pnpm', 'yarn', 'bun') and rest[:1] in (['exec'], ['dlx'], ['x'])):
            if w0 not in ('npx', 'bunx'):
                rest = rest[1:]
            rest = [x for x in rest if not x.startswith('-')]
            if rest and os.path.basename(rest[0]) in TEST_RUNNERS:
                return True
            if rest[:2] == ['playwright', 'test']:
                return True
            continue
        if w0 in ('npm', 'pnpm', 'yarn', 'bun'):
            rest = [x for x in rest if not x.startswith('-')]
            if rest[:1] == ['run']:
                rest = rest[1:]
            if rest and (rest[0] == 't' or rest[0].startswith('test') or rest[0] in TEST_RUNNERS):
                return True
    return False


def _pgid(pid):
    try:
        return os.getpgid(pid)
    except OSError:
        return pid


def _stop_hint(pid, table):
    """How to stop an attached run. The process-group kill is offered only when that group is the run's own, never a
    group a claude ancestor (the agent's own CLI) is in."""
    g = _pgid(pid)
    if any(CLAUDE_RE.search(table[q].args) and _pgid(q) == g for q in ancestors(pid, table)):
        return 'TaskStop on its task'
    return 'TaskStop on its task, or kill its whole process group: kill -- -%d' % g


def mode_guard(table, a, session):
    """-> (runs to end, attached runs that block)."""
    me, kids, prot = os.getuid(), children_map(table), protected_pids(table, a.pid_dir)
    cands = []
    for p in table.values():
        if p.uid != me or p.pid in prot or not HEAVY_RE.search(p.args):
            continue
        env = env_of(p)
        if env and env.get('CLAUDE_CODE_SESSION_ID') == session:
            cands.append(p.pid)
    roots = dedupe_roots(cands, table)
    picked, attached = [], []
    for r in roots:
        anc = ancestors(r, table)
        if any(CLAUDE_RE.search(table[q].args) for q in anc):
            attached.append(r)
            continue
        unit = subtree(r, kids)
        why = unit_blocker(unit, table, prot)
        if why:
            log_line(a.log, 'guard %s: kept %s (%s)' % (session, describe(r, unit, table), why))
            continue
        picked.append((r, unit))
    return picked, attached


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument('--session', metavar='ID')
    g.add_argument('--sweep', action='store_true')
    g.add_argument('--guard', action='store_true', help='PreToolUse hook JSON on stdin')
    ap.add_argument('--min-age', type=int, default=900, help='--sweep: test/build runner trees at least this old (seconds)')
    ap.add_argument('--dead-min-age', type=int, default=120, help='--sweep: any tree of an ended session at least this old')
    ap.add_argument('--restrict-session', default=None, help='--sweep: only trees of this session id (tests, manual runs)')
    ap.add_argument('--pid-dir', default=None, help='pids listed in <dir>/*.pid are never touched')
    ap.add_argument('--log', default=None)
    ap.add_argument('--report', default=None, help='--sweep: file listing pipeline orphans left alone')
    ap.add_argument('--grace', type=float, default=3.0, help='seconds between SIGTERM and SIGKILL')
    ap.add_argument('--table', default=None, help='JSON process table instead of the live one (tests)')
    ap.add_argument('--dry-run', action='store_true')
    ap.add_argument('--time-limit', type=float, default=None,
                    help='seconds before giving up (default 20 for --guard, 60 otherwise; 0 = none)')
    a = ap.parse_args(argv)
    _time_limit(a.time_limit if a.time_limit is not None else (20 if a.guard else 60))

    if a.guard:
        try:
            raw = sys.stdin.read()
            data = json.loads(raw) if raw.strip() else {}
            cmd = ((data.get('tool_input') or {}).get('command')) or ''
            session = data.get('session_id') or os.environ.get('CLAUDE_CODE_SESSION_ID', '')
            if not os.environ.get('PIPELINE_AGENT') or not session or not is_test_command(cmd):
                return 0
            table = load_fixture(a.table) if a.table else load_live()
            picked, attached = mode_guard(table, a, session)
        except Exception as e:  # a resource guard fails open
            log_line(a.log, 'guard: fail-open: %r' % (e,))
            return 0
        for r, unit in picked:
            print('END %s' % describe(r, unit, table))
            log_line(a.log, 'guard %s: ended abandoned run %s' % (session, describe(r, unit, table)))
        end_trees([u for _, u in picked], table, a.grace, a.dry_run)
        if attached:
            r = attached[0]
            sys.stderr.write(
                'BLOCKED: this session already has a test run in progress (pid %d, running %ds: %s). '
                'Run one test command at a time: wait for that run to finish and read its output, '
                'or stop it first (%s), then run this again.\n'
                % (r, table[r].age, table[r].args[:120], _stop_hint(r, table)))
            log_line(a.log, 'guard %s: blocked a second test run while %s is attached' % (session, describe(r, [r], table)))
            return GUARD_BLOCKED
        return 0

    try:
        table = load_fixture(a.table) if a.table else load_live()
        picked = mode_session(table, a) if a.session is not None else mode_sweep(table, a)
    except Exception as e:  # the caller alerts on exit 3 (Sentry + Slack); the stage or tick itself never fails
        log_line(a.log, 'fail: %r' % (e,))
        return 3
    label = 'session %s' % a.session if a.session is not None else 'sweep'
    try:
        for r, unit in picked:
            print('END %s' % describe(r, unit, table))
            log_line(a.log, '%s: %sended %s' % (label, 'would have ' if a.dry_run else '', describe(r, unit, table)))
        end_trees([u for _, u in picked], table, a.grace, a.dry_run)
    except Exception as e:
        log_line(a.log, 'fail: %r' % (e,))
        return 3
    return 0


if __name__ == '__main__':
    sys.exit(main())
