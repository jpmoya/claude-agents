#!/bin/bash
# Daily Buffer scheduler for ONE brand profile's blog posts. Cron runs `run-all.sh social` at 13:00 and 14:00 UTC, which
# calls this once per enabled profile; blog_social_scheduler.py gates on the profile's cadence hour in its cadence
# timezone. Schedules the social posts of new blog posts once the post is live; also called by run-blog.sh with
# --no-gate. The script logs to <logs.dir>/social-scheduler.log itself; stderr (tracebacks) is appended there too.
# Flags: --brand <b> (default: content/brands/DEFAULT), --dry-run, --no-gate (passed to the scheduler).
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
ENGINE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
BRAND=""
prev=""
for a in "$@"; do
  [ "$prev" = "--brand" ] && BRAND="$a"
  case "$a" in --brand=*) BRAND="${a#--brand=}" ;; esac
  prev="$a"
done
PROFILE_SH="$(python3 -I "$ENGINE/profile.py" ${BRAND:+"$BRAND"} --shell)" || exit 2
eval "$PROFILE_SH"
# a dry-run of a disabled profile still runs; the scheduler then never reads Buffer unless SCHED_BUFFER_FILE is set
case " $* " in
  *" --dry-run "*) exec python3 -I "$ENGINE/blog_social_scheduler.py" "$@" ;;
esac
if [ "$P_ENABLED" != 1 ]; then echo "profile $P_BRAND disabled"; exit 0; fi
LOGDIR="$P_LOGS_DIR"; mkdir -p "$LOGDIR"
exec flock -n "$LOGDIR/social-scheduler.lock" python3 -I "$ENGINE/blog_social_scheduler.py" "$@" >/dev/null 2>>"$LOGDIR/social-scheduler.log"
