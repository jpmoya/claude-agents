#!/bin/bash
# content/engine/install.sh [--dry-run] — host cutover to the versioned blog content engine (issue #873).
#
# 1. Crontab: replaces exactly the two blog cron lines (the ones running run-daily-blog.sh and
#    run-blog-social-scheduler.sh from $HOME/scripts) with
#        0 13,14 * * * <repo>/content/engine/run-all.sh weekly
#        0 13,14 * * * <repo>/content/engine/run-all.sh social
#    and rewrites the comment line directly above each. Every other line stays byte-identical.
# 2. Replaces the four pre-#873 scripts with symlinks to the repo copies (an old invocation keeps working and runs the
#    default brand), after backing each regular file up to ~/.local/share/content-engine/pre-install-backup/:
#        ~/scripts/run-daily-blog.sh             -> run-blog.sh
#        ~/scripts/run-blog-social-scheduler.sh  -> run-social.sh
#        ~/scripts/blog_merge_and_verify.py      -> blog_merge_and_verify.py
#        ~/scripts/blog_social_scheduler.py      -> blog_social_scheduler.py
# 3. Retires the old prompt: ~/.claude/scheduled-tasks/daily-blog-autopublish/SKILL.md is backed up the same way and
#    renamed to SKILL.md.retired (not symlinked: prompts/weekly-run.md is a template with {{placeholders}} that only
#    run-blog.sh renders, so nothing may read it raw from the old path).
# Idempotent: a second run changes nothing and says "no change". --dry-run prints the crontab diff and the symlink
# and retire plan, and changes nothing. <repo> is the checkout this script lives in (resolved through symlinks): it
# refuses to run from a worktree (exit 2), because cron and the symlinks would point into a directory the pipeline
# deletes. CRONTAB_FILE=<file> reads and writes that file instead of `crontab -l` / `crontab -` (tests).
# Exit 0 ok, 1 a blog cron line is missing (nothing changed), 2 usage or worktree path.
set -u
ENGINE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DRY=0
case "${1:-}" in
  "") ;;
  --dry-run) DRY=1 ;;
  *) echo "usage: install.sh [--dry-run]" >&2; exit 2 ;;
esac
case "$ENGINE" in
  */.worktrees/*) echo "install.sh: refusing to install from a worktree ($ENGINE): cron and the symlinks would point into a directory that gets deleted; run it from the installed checkout" >&2; exit 2 ;;
esac
BACKUP="$HOME/.local/share/content-engine/pre-install-backup"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

if [ -n "${CRONTAB_FILE:-}" ]; then
  cp "$CRONTAB_FILE" "$WORK/old" 2>/dev/null || : > "$WORK/old"
else
  crontab -l > "$WORK/old" 2>/dev/null || : > "$WORK/old"
fi

python3 -I - "$WORK/old" "$WORK/new" "$ENGINE" <<'PY' || exit 1
import sys
src, dst, engine = sys.argv[1:4]
jobs = [
    ("weekly", "run-daily-blog.sh",
     "# Blog content engine WEEKLY dispatcher (claude-agents content/engine, #873): run-blog.sh for every enabled brand "
     "profile in content/brands; each gates inside on its own weekday and local hour (profile cadence, timezone). "
     "13+14 UTC covers both DST states"),
    ("social", "run-blog-social-scheduler.sh",
     "# Blog content engine SOCIAL dispatcher (claude-agents content/engine, #873): run-social.sh for every enabled brand "
     "profile; each gates on its cadence hour and, once a new post is live, schedules its Buffer posts (profile slots)"),
]
lines = open(src).read().splitlines(keepends=True)
for job, old_name, comment in jobs:
    new_line = f"0 13,14 * * * {engine}/run-all.sh {job}\n"
    idx = [i for i, l in enumerate(lines) if not l.lstrip().startswith("#") and
           (l.rstrip("\n").endswith(f"/{old_name}") or f"/{old_name} " in l or l.rstrip("\n").endswith(f"/run-all.sh {job}"))]
    if len(idx) != 1:
        print(f"install.sh: expected exactly one cron line for the {job} job ({old_name} or run-all.sh {job}), found {len(idx)}; nothing changed",
              file=sys.stderr)
        sys.exit(1)
    i = idx[0]
    lines[i] = new_line
    if i > 0 and lines[i - 1].lstrip().startswith("#"):
        lines[i - 1] = comment + "\n"
    else:
        lines.insert(i, comment + "\n")
open(dst, "w").write("".join(lines))
PY

changed=0
if ! cmp -s "$WORK/old" "$WORK/new"; then
  changed=1
  echo "crontab:"
  diff -u "$WORK/old" "$WORK/new" | tail -n +3
fi

link_plan() {  # <old path> <repo target>
  local old=$1 target=$2
  if [ -L "$old" ] && [ "$(readlink -f "$old")" = "$(readlink -f "$target")" ]; then return 0; fi
  changed=1
  echo "${old#"$HOME"/} -> $target$( [ -e "$old" ] && [ ! -L "$old" ] && echo " (backup in ${BACKUP#"$HOME"/})")"
  [ "$DRY" = 1 ] && return 0
  if [ -f "$old" ] && [ ! -L "$old" ]; then
    mkdir -p "$(dirname "$BACKUP/${old#"$HOME"/}")"
    [ -e "$BACKUP/${old#"$HOME"/}" ] || cp -p "$old" "$BACKUP/${old#"$HOME"/}"
  fi
  mkdir -p "$(dirname "$old")"
  ln -sfn "$target" "$old"
}
link_plan "$HOME/scripts/run-daily-blog.sh" "$ENGINE/run-blog.sh"
link_plan "$HOME/scripts/run-blog-social-scheduler.sh" "$ENGINE/run-social.sh"
link_plan "$HOME/scripts/blog_merge_and_verify.py" "$ENGINE/blog_merge_and_verify.py"
link_plan "$HOME/scripts/blog_social_scheduler.py" "$ENGINE/blog_social_scheduler.py"

retire_plan() {  # <old path>: back up, rename to <old>.retired
  local old=$1
  if [ -L "$old" ]; then  # a symlink from an earlier install of this script: drop it, the real file is backed up
    changed=1
    echo "${old#"$HOME"/}: remove symlink (retired prompt)"
    [ "$DRY" = 1 ] || rm -f "$old"
    return 0
  fi
  [ -e "$old" ] || return 0
  changed=1
  echo "${old#"$HOME"/} -> ${old##*/}.retired (backup in ${BACKUP#"$HOME"/})"
  [ "$DRY" = 1 ] && return 0
  mkdir -p "$(dirname "$BACKUP/${old#"$HOME"/}")"
  [ -e "$BACKUP/${old#"$HOME"/}" ] || cp -p "$old" "$BACKUP/${old#"$HOME"/}"
  mv -f "$old" "$old.retired"
}
retire_plan "$HOME/.claude/scheduled-tasks/daily-blog-autopublish/SKILL.md"

if [ "$changed" = 0 ]; then echo "no change"; exit 0; fi
if [ "$DRY" = 1 ]; then echo "(dry-run: nothing changed)"; exit 0; fi
if ! cmp -s "$WORK/old" "$WORK/new"; then
  if [ -n "${CRONTAB_FILE:-}" ]; then cp "$WORK/new" "$CRONTAB_FILE"; else crontab "$WORK/new"; fi
fi
echo "installed"
