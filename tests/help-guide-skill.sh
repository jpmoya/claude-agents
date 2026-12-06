#!/usr/bin/env bash
# Regression (#918): the help-guide-writing skill exists, and the developer and reviewer agents enforce it.
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
skill="$root/skills/help-guide-writing/SKILL.md"
dev="$root/agents/fullstack-developer.md"
rev="$root/agents/code-reviewer.md"
fail=0
chk() { grep -qF -- "$2" "$1" || { echo "MISSING in ${1#$root/}: $2"; fail=1; }; }

[ -f "$skill" ] || { echo "MISSING: skills/help-guide-writing/SKILL.md"; exit 1; }
[ "$(head -1 "$skill")" = "---" ] || { echo "skill has no frontmatter"; fail=1; }
sed -n '2,/^---$/p' "$skill" | grep -qx 'name: help-guide-writing' || { echo "frontmatter lacks name: help-guide-writing"; fail=1; }
sed -n '2,/^---$/p' "$skill" | grep -q '^description: ' || { echo "frontmatter lacks description"; fail=1; }

# Skill content: real manifest and guard-test paths in both repos, the Scribe rule, the before/after example.
chk "$skill" 'e2e/help-shots/manifest.ts'
chk "$skill" 'app/e2e/help-shots/manifest.ts'
chk "$skill" 'src/lib/help/realGuides.test.ts'
chk "$skill" 'app/tests/lib/help-corpus.test.ts'
chk "$skill" 'docs/HELP_GUIDES.md'
chk "$skill" 'Scribe'
chk "$skill" 'alt text'
chk "$skill" 'never production data'
chk "$skill" 'Help: no change — '
chk "$skill" 'Before'
chk "$skill" 'After'

# Both agents point at the skill.
chk "$dev" 'help-guide-writing'
chk "$dev" '~/.claude/skills/help-guide-writing/SKILL.md'
chk "$dev" 'Help: no change — <reason>'
chk "$rev" 'help-guide-writing'

# Reviewer: HIGH (FAIL) for a missing guide update, MEDIUM for writing-rule breaks, still read-only.
chk "$rev" '**HIGH — help guides:**'
chk "$rev" 'Help: no change — <reason>'
chk "$rev" '**MEDIUM — help guide writing:**'
chk "$rev" 'You never edit code.'

exit $fail
