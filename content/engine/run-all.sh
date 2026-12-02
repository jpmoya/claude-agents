#!/bin/bash
# Cron dispatcher for the blog content engine: run-all.sh weekly|social
#   weekly  run-blog.sh --brand <b> for every ENABLED profile (profile.py --list-enabled), one after the other
#   social  run-social.sh --brand <b> for every enabled profile
# Fired at 13:00 and 14:00 UTC every day; each profile is gated inside its own run on its own cadence (weekday and
# local hour in its own timezone). A failing brand never stops the next one: it is reported (report_error.py, route
# run-all.sh) and the dispatcher exits 1 at the end. An invalid profile is skipped and reported by profile.py.
set -u
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
ENGINE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
case "${1:-}" in
  weekly) SCRIPT=run-blog.sh ;;
  social) SCRIPT=run-social.sh ;;
  *) echo "usage: run-all.sh weekly|social" >&2; exit 2 ;;
esac
rc=0
BRANDS="$(python3 -I "$ENGINE/profile.py" --list-enabled)" || rc=1
for b in $BRANDS; do
  "$ENGINE/$SCRIPT" --brand "$b"
  r=$?
  if [ "$r" != 0 ]; then
    rc=1
    python3 -I "$ENGINE/report_error.py" --route run-all.sh --brand "$b" --message "$SCRIPT --brand $b exited $r" >/dev/null 2>&1 || true
  fi
done
exit "$rc"
