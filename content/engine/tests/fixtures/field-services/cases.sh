# Dry-run cases for the field-services profile (disabled: dry-runs still run it, first line says cron skips it).
# Goldens captured from the #873 engine (this profile did not exist before). Sourced by ../../run-dry-runs.sh,
# which provides $RUN_BLOG and $RUN_SOCIAL (engine scripts, or the old home scripts-dir symlinks with --legacy-layout).
SITE_REL=benjis-field-services
D=$FXD/data
B=(--brand field-services)

# 1. Weekly gate: Wednesday 09:xx America/Toronto
run_case gate-open BLOG_GATE_NOW="2026-12-02 09:10" -- "$RUN_BLOG" --dry-run "${B[@]}"
run_case gate-wrong-hour BLOG_GATE_NOW="2026-12-02 10:10" -- "$RUN_BLOG" --dry-run "${B[@]}"
run_case gate-not-wednesday BLOG_GATE_NOW="2026-11-30 09:10" -- "$RUN_BLOG" --dry-run "${B[@]}"
# the fixture run log has a field-services daily line dated 2026-12-16
run_case gate-already-ran BLOG_GATE_NOW="2026-12-16 09:10" -- "$RUN_BLOG" --dry-run "${B[@]}"
# the fixture site has a post dated 2026-12-07
run_case gate-published-in-window BLOG_GATE_NOW="2026-12-09 09:10" -- "$RUN_BLOG" --dry-run "${B[@]}"

# 2. Post phase: held_review_posts 3 and no published line yet -> held, nothing merged
run_case post-held-for-review BLOG_GATE_NOW="2026-12-02 09:10" BLOG_DRY_RUNLOG="$D/runlog-go.jsonl" -- "$RUN_BLOG" --dry-run "${B[@]}"

# 3. Social: buffer.organization_id is null -> BUFFER BLOCKED, nothing scheduled
run_case social-org-null SCHED_NOW="2026-12-03 09:10" SCHED_PRS_FILE="$D/sched-prs.json" SCHED_POSTS_DIR="$D/sched-posts" \
  SCHED_STATE_FILE="$D/sched-state.json" SCHED_HTTP_FILE="$D/sched-http.json" SCHED_BUFFER_FILE="$D/sched-buffer.json" \
  -- "${RUN_SOCIAL[@]}" --dry-run --no-gate "${B[@]}"

# 4. Checker: Book a demo -> /demo passes C6; a benjis CTA fails it
run_case check -- node "$REPO/skills/blog-seo-aeo/check.mjs" "$FX_HOME/$SITE_REL" fs-demo-fixture-post "${B[@]}"
run_case check-wrong-cta -- node "$REPO/skills/blog-seo-aeo/check.mjs" "$FX_HOME/$SITE_REL" fs-wrong-cta-post "${B[@]}"

# 5. Insights queue snapshot (#874): no path given, so the seed comes from the profile's seed_file under the
#    fixture HOME (~/dev/benjis-content-engine/docs/research/field-services/seed-insights.md)
run_case insight-queue -- "$REPO/skills/orchestrate/push-insight-queue.sh" --dry-run "${B[@]}"

# 6. AI-tells wording checks (#892, opt-in --ai-tells)
run_case check-ai-tells -- node "$REPO/skills/blog-seo-aeo/check.mjs" "$FX_HOME/$SITE_REL" fs-demo-fixture-post "${B[@]}" --ai-tells
