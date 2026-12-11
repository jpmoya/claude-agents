# Handoff: what the expert writer returns to the blog publisher

The green-building-plants writer hands `blog-publisher` exactly what `blog-writer` hands it. The contract below is
restated from `agents/blog-writer.md` on origin/main (read 2026-12-11, at commit 2f7dcf0). If that file changes, it
wins over this note; this note does not change it.

## The draft

- One file: `<site.clone>/<site.posts_dir>/<slug>.mdx`, values from `content/engine/profile.py <brand>`.
- On a new branch `blog/<slug>`. Never commit to main.
- About 600 words; 4 to 6 `##` sections, each a question whose first sentence answers it; at least one list;
  opening is a story or a moment in a building, never a definition or a stat dump.
- Frontmatter exactly as the site rules (profile `site_rules_file`) specify. For benjis.com that is:
  `title`, `description` (150 to 160 characters), `date` (today in the profile's `timezones.post_date`, never
  future), `category` (an existing one), `author: "Benji's Team"`, `featuredImage: "/images/blog/<slug>.jpg"`, plus
  `dateModified`, `shortAnswer` (2 or 3 sentences, at most 320 characters, restating the body), `faq` (2 or 3 items
  drawn only from the body), and `serviceLink`. `featuredImageAlt` is written by the publisher after the hero is
  chosen.
- `serviceLink`: one path from the profile's `service_links`, or the profile's `fallback_link` with the reason in the
  draft notes. Never an invented route. Green wall and artificial plant pages only for Toronto content.
- Draft notes as YAML `#` comment lines at the top of the frontmatter: the `serviceLink` choice (and why, if the
  fallback), every claim dropped and why, and `# knowledge: <files under content/knowledge/green-building-plants/
  used>`.
- The last `##` section says how the brand's team helps, in what the team does (rules.md), then one CTA line in the
  profile's `cta.label` style linking to `serviceLink`.
- No em or en dashes for Benji's (JP's rule). The generic checker allows one in the body and none in frontmatter;
  other brands follow their own rules.md.
- A sources list at the end (or in the frontmatter comments): every statistic and every standard requirement with a
  named source and URL, each one a source the publisher can open (see `sources.md`, "Cite" guidance).

## Before committing

- `node ~/.claude/skills/ai-tells/check.mjs <draft path> --brand <brand>` exits 0, or each remaining rule ID and
  snippet is listed in the reply. Exit 2 means the checker failed, not the draft: say so and continue.
- The checks in `skills/green-building-plants-writing/SKILL.md`, "Before handoff".

## After committing

- Mark the seed row written: `POST $BASE/insights/queue/written?brand=<brand>` with the seed row's `id`, same token
  handling as blog-writer. `204` is done; anything else, report it and stop. Do not mark it written when you stopped
  for a duplicate post or for lack of sourceable facts.

## The reply (12 lines or fewer)

Slug, word count, sources list, knowledge files used, `serviceLink`, claims dropped and why, and
`Missing knowledge:` with each missing path (or `none`).

## Revision round

If the publisher returns `Check:` / `Sentence:` / `Reason:`, rewrite only that sentence on the existing
`blog/<slug>` branch from sources already read (this knowledge base first), never adding a fact. A certification
claim becomes a description of the standard only. A link blocked by bot protection is swapped for a checkable copy
(for Fitwel, the Help Center API URL; for WELL, the v2-api feature URL) or the sentence is rewritten. Keep
`shortAnswer`, `faq`, `description` and sources consistent, rerun the AI-tells check, commit, and reply with the new
sentence and its source. One round only.
