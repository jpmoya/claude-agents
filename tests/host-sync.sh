#!/bin/bash
# bin/memory-sync.py + bin/host-drift.py manifest sanity (docs/host-sync.md). No network, no real HOME.
set -u
R=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); fail=0
ok() { [ "$1" = "$2" ] && echo "  ok   $3" || { echo "  FAIL $3 (got '$1', want '$2')"; fail=1; }; }
python3 -c "import json;json.load(open('$R/infra/host-manifest.json'))" ; ok $? 0 "manifest is valid JSON"
ok "$(grep -ciE 'xox[bp]-|ghp_|gho_|eyJ' "$R/infra/host-manifest.json")" 0 "manifest holds no secret-looking values"
git init -q --bare -b main "$T/r.git"
for h in mac vm; do mkdir -p "$T/$h/.claude/pipeline"; echo "MEMORY_REMOTE=$T/r.git" > "$T/$h/.claude/pipeline/memory-sync.conf"
  e=$(echo "$T/$h" | sed 's#[/.]#-#g'); mkdir -p "$T/$h/.claude/projects/$e/memory"; echo "- [$h](x.md)" > "$T/$h/.claude/projects/$e/memory/MEMORY.md"; echo "$h" > "$T/$h/.claude/projects/$e/memory/only-$h.md"; done
echo "token = ghp_abcdefghijklmnopqrstuvwxyz0123456789" > "$(ls -d "$T"/vm/.claude/projects/*/memory)/leak.md"
s() { HOME=$T/$1 HOST_ID=$1 python3 "$R/bin/memory-sync.py" >/dev/null 2>&1; }
s mac; s vm; s mac
ok "$(ls "$T"/mac/.claude/projects/*/memory | grep -c 'only-vm.md')" 1 "vm file reached the mac"
ok "$(ls "$T"/vm/.claude/projects/*/memory | grep -c 'only-mac.md')" 1 "mac file reached the vm"
ok "$(git -C "$T/r.git" ls-tree -r --name-only main | grep -c leak)" 0 "credential-looking file was not pushed"
ok "$(grep -c . "$T"/mac/.claude/projects/*/memory/MEMORY.md)" 2 "MEMORY.md line-unioned"

# ---- #889: a missing local note, per-file errors, error capture
M=$(ls -d "$T"/mac/.claude/projects/*/memory); STORE=$T/mac/.claude/memory-store; PIPE=$T/mac/.claude/pipeline
REL=$(git -C "$R" rev-parse HEAD)
run() { out=$(HOME=$T/mac HOST_ID=mac python3 "$R/bin/memory-sync.py" 2>&1); rc=$?; }
has() { case "$out" in *"$1"*) echo 1 ;; *) echo 0 ;; esac; }
state() { python3 -c "import json,sys;print(json.load(open('$PIPE/memory-sync.state.json')).get(sys.argv[1]))" "$1"; }
hash() { python3 -c "import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())" "$1" 2>/dev/null; }
remote() { git -C "$T/r.git" show "main:memory/$1" 2>/dev/null; }
exists() { [ -e "$1" ] && echo 1 || echo 0; }

echo "-- missing local note is restored"
cp "$M/only-mac.md" "$T/only-mac.orig"; rm "$M/only-mac.md" "$PIPE/memory-sync.last-ok"
touch -t 200001010000 "$PIPE/memory-sync.state.json"; touch -t 200101010000 "$T/ref"; run
ok "$rc" 0 "deleted local note: exit 0"
ok "$(has Traceback)" 0 "deleted local note: no traceback"
[ "$rc" = 0 ] || printf '%s\n' "$out" | tail -3
cmp -s "$T/only-mac.orig" "$M/only-mac.md"; ok $? 0 "deleted local note restored byte-identical"
ok "$([ "$PIPE/memory-sync.state.json" -nt "$T/ref" ] && echo 1 || echo 0)" 1 "state file written"
ok "$(state home/only-mac.md)" "$(hash "$T/only-mac.orig")" "state holds the store hash"
ok "$(exists "$PIPE/memory-sync.last-ok")" 1 "last-ok written"
rm "$M/only-mac.md"; echo "changed on vm" > "$(ls -d "$T"/vm/.claude/projects/*/memory)/only-mac.md"; s vm; run
ok "$(cat "$M/only-mac.md" 2>/dev/null)" "changed on vm" "missing locally and changed in store: store copy taken"
ok "$(HOME=$T/mac HOST_ID=mac python3 -c "import runpy;print(runpy.run_path('$R/bin/memory-sync.py')['secret_hit'](None))" 2>/dev/null)" False "secret_hit(None) is False"

echo "-- missing in store, present locally is still pushed"
git -C "$STORE" rm -q memory/home/only-mac.md; git -C "$STORE" commit -qm "drop note"; git -C "$STORE" push -q origin HEAD:main
ok "$(remote home/only-mac.md)" "" "setup: note gone from the store"
run
ok "$rc" 0 "mirror: exit 0"
ok "$(remote home/only-mac.md)" "changed on vm" "mirror: note pushed back to the store"

echo "-- one failing file does not abort the run"
# (chmod 000 does not stop root: run this suite as a normal user)
P2="$M/../../$(basename "$(dirname "$M")")-zzproj/memory"; mkdir -p "$P2"
echo "CANARY-locked-content" > "$M/locked.md"; run
OLD=$(state home/locked.md)
echo "after the locked one" > "$M/zz-after.md"; echo "second project" > "$P2/other.md"; chmod 000 "$M/locked.md"
rm "$PIPE/memory-sync.last-ok"; run
ok "$([ "$rc" != 0 ] && echo 1 || echo 0)" 1 "per-file error: exit non-zero"
ok "$(has Traceback)" 0 "per-file error: no traceback"
ok "$(printf '%s\n' "$out" | grep -cx 'memory-sync: error on home/locked.md: PermissionError')" 1 "per-file error: reported by key/path and type"
ok "$(has "$T")$(has CANARY)" 00 "per-file error: output holds no absolute path or content"
ok "$(remote home/zz-after.md)" "after the locked one" "later file in the same project still pushed"
ok "$(remote path-zzproj/other.md)" "second project" "next project still synced"
ok "$(state home/locked.md)" "$OLD" "failed file: state entry not advanced"
ok "$(state path-zzproj/other.md)" "$(hash "$P2/other.md")" "state still saved for the other files"
ok "$(exists "$PIPE/memory-sync.last-ok")" 0 "per-file error: last-ok not written"

echo "-- error capture (local Sentry stub)"
mkdir "$T/events"
python3 - "$T/events" "$T/port" <<'PY' &
import http.server, os, sys
d, portfile = sys.argv[1:]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        n = len(os.listdir(d))
        open(os.path.join(d, str(n)), "wb").write(f"{self.path}\n{self.headers['X-Sentry-Auth']}\n".encode() + body)
        self.send_response(200); self.end_headers()
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile + ".tmp", "w").write(str(srv.server_port)); os.rename(portfile + ".tmp", portfile)
srv.serve_forever()
PY
STUB=$!; trap 'kill $STUB 2>/dev/null' EXIT
for _ in $(seq 100); do [ -s "$T/port" ] && break; sleep 0.1; done
export no_proxy=127.0.0.1
events() { ls "$T/events" | wc -l | tr -d ' '; }
run
ok "$(events)" 0 "no SENTRY_DSN: nothing sent"
ok "$(has report)$(has SENTRY)" 00 "no SENTRY_DSN: silent"
cp "$PIPE/memory-sync.conf" "$T/conf.orig"
echo "SENTRY_DSN=http://pubkey@127.0.0.1:$(cat "$T/port")/42" >> "$PIPE/memory-sync.conf"
run
ok "$(events)" 1 "per-file error: exactly one event captured"
# prints "ok" or what is wrong with the one captured event
check_event() { python3 - "$T/events/0" "$REL" "$1" "$2" "$T" <<'PY' 2>&1 | tail -1
import json, sys
path, rel, etype, key, tmp = sys.argv[1:]
url, auth, header, item, payload = open(path).read().split("\n", 4)
e = json.loads(payload)
assert url == "/api/42/envelope/" and "sentry_key=pubkey" in auth, (url, auth)
assert json.loads(item)["type"] == "event"
for k, v in (("release", rel), ("environment", "mac")):
    assert e[k] == v and e["tags"][k] == v, (k, e.get(k))
assert e["tags"]["route"] == "memory-sync", e["tags"]
assert e["tags"].get("project", "") == key, e["tags"]
assert [v["type"] for v in e["exception"]["values"]] == [etype], e["exception"]
for leak in ("CANARY", "locked", "zz-after", "r.git", tmp):
    assert leak not in payload, "leaked " + leak
assert "server_name" not in e
print("ok")
PY
}
ok "$(check_event PermissionError home)" ok "event has release/environment/route tags and no content, filename or remote"
chmod 644 "$M/locked.md"; run
ok "$rc" 0 "readable again: clean run"
ok "$(exists "$PIPE/memory-sync.last-ok")" 1 "clean run writes last-ok again"

rm -f "$T"/events/*; cp "$PIPE/memory-sync.state.json" "$T/state.orig"; echo "not json" > "$PIPE/memory-sync.state.json"; run
ok "$([ "$rc" != 0 ] && echo 1 || echo 0)" 1 "unhandled exception: exit non-zero"
ok "$(events)" 1 "unhandled exception: one event captured"
ok "$(check_event JSONDecodeError '')" ok "unhandled exception: event tagged, no content"
cp "$T/state.orig" "$PIPE/memory-sync.state.json"

echo "SENTRY_DSN=http://pubkey@127.0.0.1:1/42" >> "$PIPE/memory-sync.conf"   # nothing listens: last value wins
chmod 000 "$M/locked.md"; echo "while sentry is down" > "$M/zz-down.md"; run
ok "$(has Traceback)" 0 "unreachable Sentry: no traceback"
ok "$(has 'could not report the error: URLError')" 1 "unreachable Sentry: said so"
ok "$(remote home/zz-down.md)" "while sentry is down" "unreachable Sentry: sync still completes"
chmod 644 "$M/locked.md"; cp "$T/conf.orig" "$PIPE/memory-sync.conf"

echo "-- an unreadable file in the store copy does not hold back the others"
echo stuck > "$STORE/memory/home/stuck.md"; chmod 000 "$STORE/memory/home/stuck.md"; echo "past the stuck one" > "$M/zz-past.md"; run
ok "$(remote home/zz-past.md)" "past the stuck one" "other files still committed and pushed"
rm -f "$STORE/memory/home/stuck.md"

echo "-- a write that fails half way leaves the file as it was"
V=$(ls -d "$T"/vm/.claude/projects/*/memory)
echo "small original" > "$M/big.md"; run; s vm
python3 -c "open('$V/big.md','w').write('x' * 200000)"; s vm
git -C "$STORE" pull -q --rebase origin main
out=$(ulimit -f 100; HOME=$T/mac HOST_ID=mac python3 "$R/bin/memory-sync.py" 2>&1); rc=$?
ok "$([ "$rc" != 0 ] && echo 1 || echo 0)$(has 'error on home/big.md: OSError')" 11 "setup: the write failed and was reported"
ok "$(cat "$M/big.md" | head -c 40)" "small original" "local file not truncated by the failed write"
ok "$(ls -A "$M" | grep -c 'tmp')" 0 "no temp file left behind"
run
ok "$rc$(wc -c < "$M/big.md" | tr -d ' ')$(remote home/big.md | wc -c | tr -d ' ')" 0200000200000 "next run takes the store copy; store intact"
echo "-- a project with no local memory folder is restored where its project folder is known"
PJ=$T/mac/.claude/projects; ME=$(echo "$T/mac" | sed 's#[/.]#-#g'); VPJ=$T/vm/.claude/projects; VE=$(echo "$T/vm" | sed 's#[/.]#-#g')
run; cp -R "$PJ/$ME/memory" "$T/home.orig"
rm -rf "$PJ/$ME" "$PJ/$ME-zzproj/memory"; run   # home: whole project folder gone; zzproj: only its memory folder
ok "$rc" 0 "no local memory folder: exit 0"
diff -r "$T/home.orig" "$PJ/$ME/memory" >/dev/null 2>&1; ok $? 0 "home notes all restored byte-identical"
ok "$(cat "$PJ/$ME-zzproj/memory/other.md" 2>/dev/null)" "second project" "existing project folder gets its memory back"

mkdir -p "$VPJ/$VE-vmonly/memory" "$VPJ/$VE-claude-agents/memory"
echo "vm only" > "$VPJ/$VE-vmonly/memory/v.md"; echo "repo note" > "$VPJ/$VE-claude-agents/memory/r.md"; s vm
rm "$PIPE/memory-sync.last-ok"; run
ok "$rc$(exists "$PIPE/memory-sync.last-ok")" 01 "unknown projects are not an error"
ok "$(exists "$PJ/$ME-vmonly")$(exists "$PJ/$ME-claude-agents")$(exists "$PJ/$ME-dev-claude-agents")" 000 "no folder invented for a project this host does not have"
ok "$(printf '%s\n' "$out" | grep -c 'not restored.*path-vmonly, repo-claude-agents$')" 1 "unrestorable projects are named"
mkdir -p "$T/mac/dev/claude-agents"; run   # a checkout alone: the project folder's name would be a guess
ok "$(exists "$PJ/$ME-dev-claude-agents")$(printf '%s\n' "$out" | grep -c 'not restored.*repo-claude-agents')" 01 "checkout without a project folder: no folder created"
mkdir -p "$PJ/$ME-dev-claude-agents"; run
ok "$(cat "$PJ/$ME-dev-claude-agents/memory/r.md" 2>/dev/null)" "repo note" "project folder exists: repo memory restored into it"
ok "$(exists "$PJ/$ME-claude-agents")$(has repo-claude-agents)" 00 "and nowhere else"
rm -rf "$T/mac/dev" "$PJ/$ME-dev-claude-agents"; mkdir -p "$PJ/$ME-claude-agents" "$PJ/$ME-dev-claude-agents"; run
ok "$(exists "$PJ/$ME-dev-claude-agents/memory/r.md")$(exists "$PJ/$ME-claude-agents/memory")" 10 "two matching folders: this host's path wins"

echo "-- two conflicts on the same day keep both local versions"
VM=$VPJ/$VE/memory; M=$PJ/$ME/memory
mkdir -p "$M"; echo base > "$M/n.md"; run; s vm   # (mkdir: independent of the restore cases above)
clash() { echo "$1" > "$VM/n.md"; s vm; echo "$2" > "$M/n.md"; run; s vm; }
copies() { cat "$M"/n.conflict-mac-*.md 2>/dev/null | sort | tr '\n' ' '; }
clash store-1 local-1; clash store-2 local-2
ok "$(copies)" "local-1 local-2 " "both local versions kept"
ok "$(git -C "$T/r.git" ls-tree --name-only main memory/home/ | grep -c 'n.conflict-mac-')" 2 "both conflict copies pushed"
ok "$(cat "$M/n.md")" store-2 "store copy won"
clash store-3 local-2
ok "$(copies)" "local-1 local-2 " "same content again: no extra copy"

rm -rf "$T"; exit $fail
