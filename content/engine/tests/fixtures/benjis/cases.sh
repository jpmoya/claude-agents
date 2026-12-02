# Dry-run cases for the benjis profile. Sourced by ../../run-dry-runs.sh, which provides run_case,
# $ENGINE, $REPO, $FXD (this directory) and $FX_HOME. Every command here was also run against the
# pre-#873 engine to capture golden/benjis/ (AC 5.1): the commands carry no --brand, so they also
# prove that an invocation without --brand still behaves as before.
SITE_REL=dev/benjis-newwebsite
D=$FXD/data

# 1. Weekly gate (run-blog.sh, formerly run-daily-blog.sh)
run_case gate-open BLOG_GATE_NOW="2026-11-30 09:10" -- "$ENGINE/run-blog.sh" --dry-run
run_case gate-wrong-hour BLOG_GATE_NOW="2026-11-30 10:10" -- "$ENGINE/run-blog.sh" --dry-run
run_case gate-not-monday BLOG_GATE_NOW="2026-12-01 09:10" -- "$ENGINE/run-blog.sh" --dry-run
# the fixture run log has a daily line dated 2026-12-14
run_case gate-already-ran BLOG_GATE_NOW="2026-12-14 09:10" -- "$ENGINE/run-blog.sh" --dry-run
# the fixture site has a post dated 2026-12-04, three days before
run_case gate-published-in-window BLOG_GATE_NOW="2026-12-07 09:10" -- "$ENGINE/run-blog.sh" --dry-run

# 2. Post phase (merge, live check, social scheduler), driven by a fixture run log
SCHED=(SCHED_NOW="2026-12-02 09:10" SCHED_PRS_FILE="$D/sched-prs.json" SCHED_POSTS_DIR="$D/sched-posts"
       SCHED_STATE_FILE="$D/sched-state.json" SCHED_HTTP_FILE="$D/sched-http.json" SCHED_BUFFER_FILE="$D/sched-buffer.json")
MERGE=(BLOGMERGE_PR_FILE="$D/merge-pr.json" BLOGMERGE_HTTP_FILE="$D/merge-http.json")
run_case post-go BLOG_GATE_NOW="2026-11-30 09:10" BLOG_DRY_RUNLOG="$D/runlog-go.jsonl" "${MERGE[@]}" "${SCHED[@]}" -- "$ENGINE/run-blog.sh" --dry-run
run_case post-ci-red BLOG_GATE_NOW="2026-11-30 09:10" BLOG_DRY_RUNLOG="$D/runlog-go.jsonl" BLOGMERGE_PR_FILE="$D/merge-pr-ci-red.json" BLOGMERGE_HTTP_FILE="$D/merge-http.json" "${SCHED[@]}" -- "$ENGINE/run-blog.sh" --dry-run
run_case post-not-live BLOG_GATE_NOW="2026-11-30 09:10" BLOG_DRY_RUNLOG="$D/runlog-go.jsonl" BLOGMERGE_PR_FILE="$D/merge-pr.json" BLOGMERGE_HTTP_FILE="$D/merge-http-not-live.json" "${SCHED[@]}" -- "$ENGINE/run-blog.sh" --dry-run
run_case post-holds BLOG_GATE_NOW="2026-11-30 09:10" BLOG_DRY_RUNLOG="$D/runlog-holds.jsonl" "${MERGE[@]}" "${SCHED[@]}" -- "$ENGINE/run-blog.sh" --dry-run
run_case post-held BLOG_GATE_NOW="2026-11-30 09:10" BLOG_DRY_RUNLOG="$D/runlog-held.jsonl" "${MERGE[@]}" "${SCHED[@]}" -- "$ENGINE/run-blog.sh" --dry-run

# 3. Insights queue snapshot
run_case insight-queue -- "$REPO/skills/orchestrate/push-insight-queue.sh" --dry-run "$D/seed-insights.md"

# 4. Social scheduler: one organisation, three channels, one existing Buffer post for another slug
run_case social "${SCHED[@]}" -- python3 -I "$ENGINE/blog_social_scheduler.py" --dry-run --no-gate
run_case social-gate-closed SCHED_NOW="2026-12-02 10:10" "${SCHED[@]:1}" -- python3 -I "$ENGINE/blog_social_scheduler.py" --dry-run

# 5. SEO/AEO checker, offline, on a published post vendored from the site
run_case check -- node "$REPO/skills/blog-seo-aeo/check.mjs" "$FX_HOME/$SITE_REL" winter-dry-air-office-plants
