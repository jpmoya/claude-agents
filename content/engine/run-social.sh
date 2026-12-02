#!/bin/bash
# Daily Buffer scheduler for blog posts (cron 13:00 and 14:00 UTC; blog_social_scheduler.py gates on 09:xx Toronto).
# Schedules the social posts of new blog posts (merged by the Monday run) once the post is live; also called by the Monday run with --no-gate. The script logs to
# ~/logs/blog-autopublish/social-scheduler.log itself; stderr (tracebacks) is appended there too.
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
LOGDIR="$HOME/logs/blog-autopublish"; mkdir -p "$LOGDIR"
case " $* " in
  *" --dry-run "*) exec python3 -I "$HOME/scripts/blog_social_scheduler.py" "$@" ;;
esac
exec flock -n "$LOGDIR/social-scheduler.lock" python3 -I "$HOME/scripts/blog_social_scheduler.py" "$@" >/dev/null 2>>"$LOGDIR/social-scheduler.log"
