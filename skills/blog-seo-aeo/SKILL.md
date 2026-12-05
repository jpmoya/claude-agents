---
name: blog-seo-aeo
description: SEO, AEO and GEO pass for one blog post of one brand profile (the profile's site repo, <posts_dir>/<slug>.mdx). Runs every optimisation as a checkable condition, covering copy, frontmatter that feeds the JSON-LD (Article, BreadcrumbList, FAQPage), canonical, Open Graph and Twitter tags, alt text, robots.txt AI-crawler rules, llms.txt and sitemap lastmod, with check.mjs proving each one. Used by blog-publisher in Step 1 (copy and frontmatter) and Step 3 (rendered output). Also checks the wording for common AI-writing tells (A1 to A10, `--ai-tells`). Never adds a fact that is not in the post or its sources.
---

# Blog SEO / AEO / GEO pass

One post at a time. The checker is read-only. You make the edits, then rerun it until every line says PASS.

The brand profile (`content/engine/profile.py <brand>` in the claude-agents checkout) gives the checker its domain, blog path, posts dir, CTA pattern (C6), banned alt-text words (F6), sitemap URL (R18) and the post-date timezone (F2). Pass `--brand <brand>` (default: the profile named in `content/brands/DEFAULT`) or `--profile-json <file>`.

```
node ~/.claude/skills/blog-seo-aeo/check.mjs <site-dir> <slug> --brand <brand> --ai-tells                      # phase A: static + AI tells
node ~/.claude/skills/blog-seo-aeo/check.mjs <site-dir> <slug> --brand <brand> --base-url http://localhost:3000 --live   # phase B: rendered + live links
```

Exit codes: 0 means all checks pass, 1 means at least one FAIL, and 2 means a usage or tooling error, such as running `npm ci` first. Every check, the AI tells included, is PASS or FAIL.

## Ground rule: no new facts

`shortAnswer`, FAQ answers, H2 lead sentences and alt text may only restate what is already in the post body or in its listed sources. Keep every caveat the body gives, such as study limits, "one possible cause" or "care is optional". If a check can only pass by adding a claim, leave the check failing and report it. All of the site rules (profile `site_rules_file`) and the brand's rules.md still apply, including no prices, no speed promises and no client names.

## Phase A: copy and frontmatter (publisher Step 1)

F4, F5 and F6 depend on the hero, so they pass only after publisher Step 2. Rerun Phase A once the hero is saved.

Each of these has a check ID in check.mjs.

**Copy**

- C1: The title is 20 to 60 characters and holds the primary keyword. The keyword part is your judgment; there is no check for it.
- C2: The description is 150 to 160 characters and holds the keyword.
- C3: The post has 4 to 6 `##` sections.
- C4: Every H2 is a question.
  - Its first sentence answers that question directly, for example "Yes.", "Because…" or the number. This part is judgment.
- C5: The whole file has at most one em or en dash. Replace the others with a full stop or a comma.
- C6: The post ends with a closing line in the profile's `cta.label` style matching `cta.text_pattern`, linking an internal path (exactly `cta.path` when the profile sets one).
- C7: The post has at least one internal link besides the CTA.

**Frontmatter that feeds the schema** (the template reads these keys)

- F1: The required keys are present: `title`, `description`, `date`, `category`, `author` and `featuredImage`.
- F2: `date` is today or earlier, in the profile's `timezones.post_date`.
- F3: `dateModified` is set, at least `date` and at most today.
  - It drives the sitemap `lastmod`, Article `dateModified` and `article:modified_time`.
  - Bump it on every substantive edit.
- F4: The `featuredImage` file exists. Hero rules stay in blog-publisher Step 2, and a hero is required.
- F5 and F6: `featuredImageAlt` is 20 to 150 characters and describes what the photo shows. It never contains a word from the profile's `alt_text.banned_words`. Write it after the hero is chosen.
- F7: `shortAnswer` is 2 or 3 sentences and at most 320 characters. It answers the post's main buyer question and is rendered at the top of the page and in llms.txt.
- F8 and F9: `faq` has 2 or 3 items. Every question ends in `?` and every answer comes from the body. This feeds FAQPage JSON-LD and the visible FAQ.
- F10: There are no em or en dashes in frontmatter text.

### AI tells (`--ai-tells`)

Wording patterns typical of AI-written prose, after Wikipedia's "Signs of AI writing" guide. The check runs only on the post being published (Phase A with `--ai-tells`), never as a sweep: published posts are not re-checked or failed retroactively. Every A-check is strict: it FAILs at its trigger point below, and a post passes Phase A only with zero FAILs, A1 to A10 included.

The writer-facing guide is `~/.claude/skills/ai-tells/SKILL.md`: what each tell is, how to rewrite it per brand without adding a fact, and a runner (`~/.claude/skills/ai-tells/check.mjs`) for a draft, a text file or a page URL. The rules themselves live only in `ai-tells.mjs` here. For dashes, A10 applies the C5 threshold to the scanned text; C5 (the whole file) and F10 (none in frontmatter) still apply to posts.

The checks read `title`, `description`, `shortAnswer`, every `faq` question and answer, and the body without code blocks, inline code, HTML/JSX tags and link URLs (link text is kept). Curly quotes count as straight ones. Rates are per 1000 of those words. Each line's detail is the hit count and up to 3 matched snippets.

- A1: AI-favoured words (whole word, such as delve, robust, seamless, pivotal, journey, crucial, vital, enhance). FAIL on 1 or more hits.
- A2: Stock phrases (such as "it's worth noting", "in today's", "when it comes to", "a wide range of", "more than just", "navigate the"). FAIL on 1 or more hits.
- A3: Negative parallelism: "not just/merely/simply X", "not only X, but Y", "It's not X, it's Y", a sentence opening "At the end of the day,", "whether you're X or Y", "not because X, but Y". FAIL on 1 or more hits.
- A4: Trailing commentary clauses (", highlighting...", ", ensuring...", ", making it...", ", allowing you..."). FAIL on 1 or more.
- A5: Sentences opening with "Additionally,", "Furthermore,", "Moreover,", "Ultimately,", "In addition,", "Overall,", "Notably,", "Importantly,", "Consequently," or "Indeed,". FAIL on 1 or more.
- A6: Lists of three ("a, b and c"). FAIL above 8 per 1000 words.
- A7: Emoji. FAIL on 1 or more.
- A8: Title Case headings (3 or more words longer than 3 letters, all capitalised). FAIL on 1 or more.
- A9: `- **Label:** text` bullets. FAIL on 4 or more.
- A10: Em and en dashes, counted together. FAIL on 2 or more.

Two optional keys in the brand's `profile.yml` adjust A1 and A2 (each a list of non-empty strings; `profile.py` rejects anything else):

```yaml
ai_tells:
  extra_banned_words: [synergistic]   # added to the A1 list (whole word, case-insensitive)
  allow_words: [journey]              # removes a matching A1 word or A2 phrase, for a brand that legitimately uses it
```

Fix a tell by rewriting the sentence in the brand's voice (rules.md and the tone file), never by adding a claim, then rerun. If an A FAIL can only be fixed by changing the meaning or adding a claim, leave it failing: the post is held (blog-publisher Step 1) and the rule ID and snippet are reported.

## Phase B: rendered output (publisher Step 3, after the hero and the build)

Run `npm ci && npm run build && npm start` in the post branch's worktree. `npm ci` is required because a worktree otherwise picks up the parent checkout's stale `node_modules`, then run the checker with `--base-url`. Pass `--live` too so it curls every internal link on the profile's `domain`.

**Template, checked per post**

- R1: The page returns 200.
- R2: The canonical is `<domain><blog_path>/<slug>`.
- R3 to R7:
  - `og:url` equals the canonical.
  - `og:type` is `article`.
  - `og:image` is an absolute https URL.
  - `og:image:alt` equals `featuredImageAlt`.
  - `article:modified_time` equals `dateModified`.
- R8 and R9: `twitter:card` is `summary_large_image`, with an absolute `twitter:image`.
- R10 to R14: The JSON-LD parses and holds these nodes:
  - an Article node with url, dateModified and image
  - a BreadcrumbList node that ends at the post
  - an Organization node
  - a FAQPage node with one Question per faq item
- R15: The hero `<img>` alt equals `featuredImageAlt`.
- R16: The short answer is rendered on the page.

**Site files: robots, llms and sitemap**

- R17: robots.txt does not disallow `/` for `*` or for any search or answer bot. The bots checked are Googlebot, Bingbot, OAI-SearchBot, ChatGPT-User, PerplexityBot, Claude-SearchBot and Claude-User.
  - Training-only crawlers are a separate decision: GPTBot, ClaudeBot, CCBot, Applebot-Extended, Meta-ExternalAgent, Bytespider and cohere-training-data-crawler.
  - Their disallows are a site decision (for one site they sit in a PR held for counsel review). Do not add or remove them in a post PR.
- R18: robots.txt points to `<domain>/sitemap.xml`.
- R19: llms.txt lists the post. Its "Recent guides" section has the 10 newest posts with their `shortAnswer`.
- R20: sitemap.xml lists the post with `lastmod` equal to `dateModified`.
- L1: Every internal link in the body returns 200 on the profile's `domain` with no redirect.

## When a template or site check fails

A post PR changes only `content/blog/<slug>.mdx` and its hero image. If an R check fails because the template, robots, llms or sitemap code is wrong or missing, the post does not publish. Report the failing IDs to JP. Never patch template code inside a post PR.

## Report

List the check IDs that failed and how each was fixed, any A-check that held the post and why, and quote the final `ALL PASS` line from both phases.
