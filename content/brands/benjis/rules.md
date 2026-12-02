# benjis.com: brand rules for the blog engine

The blog-writer and blog-publisher agents load this file with `content/engine/profile.py benjis`. Mechanism lives in the
agents; every brand rule lives here or in `profile.yml` (values such as the domain, CTA, service links, photo folder,
timezones and Buffer slots). Where this file and the agents disagree, this file wins for benjis.com.

## Who we write for

Benji's: office plant design, installation and maintenance; Toronto and the GTA, Vancouver new in 2026. Readers are
office and facility managers buying plant care. Posts are grounded in cited sources and Benji's own service experience.
The seed row's `angle` is the Benji's angle (what care visits see, what an install decides).

## Claims

- Company credentials: only "40+ years in business" and "500+ spaces serviced". Use them only as credentials, never as
  a promise.
- No prices, quote or install timelines, speed promises, or "cheap / affordable / discount". No ROI, certification or
  medical claims.
- Client names never in body copy; attribute by role and company type only.
- Artificial plants and green walls: Toronto-only; no fire-rated, certified, or UV-protected claims. When linking them,
  only link the Toronto pages (`/green-walls-toronto`, `/artificial-plants-toronto`). Before publishing, confirm there
  are no artificial-plant claims outside Toronto.

## Vocabulary

- Care is optional. Live plants get "care visits"; artificial plants get "refresh visits".

## Links

- Check `serviceLink` and every internal link on the profile `domain` host, https://www.benjis.com:
  use `www`, because the apex redirects (benjis.com -> www.benjis.com).

## Closing section

- The last `##` section says how Benji's team helps with the problem or insight the post discusses, in what the team
  does: for example a seasonal assessment, monthly visits covering soil, repositioning, fertilizing and pest monitoring.
- It ends with one CTA line in the profile's `cta.label` style, linking to `serviceLink`, for example
  `[Talk to Benji's about plant maintenance →](/services/plant-maintenance)`.

## Hero image (profile `photos`: brand-photos-first, unsplash-fallback)

- Brand photos come first: Benji's photos from the Drive folder in `photos.drive_folder_id`. Stock (Unsplash) is
  allowed only under the publisher's rule order and the thresholds in `photos.relevance` and
  `photos.stock_max_quarter_share`.
- Stock is never presented as Benji's work, sites or clients, and never used on case-study or portfolio pages.
- Ledger source IDs: `benjis-drive:FILE_ID` for a Benji's photo, `unsplash:PHOTO_ID` for stock. Older posts with no
  `# hero:` line: read their source from the Unsplash credit line in the body (stock) or treat them as Benji's.
- Brand photos: download with `download_file_content`, resize with `sips -Z 2000`, target under 600KB.
- Unsplash candidates must be Toronto-neutral (no recognizable city landmark or skyline), in addition to the
  publisher's general stock rules.
- Alt text never mentions Benji's, a client, Toronto, Vancouver or "our" (`alt_text.banned_words`).

## Known conflict (open for JP and Ximena)

`benjis-newwebsite/.claude/rules/blog-content.md` says "never stock" (and "real Benji's photos") while the hero rule
allows Unsplash. Until they resolve it, the publisher's rule applies. Not edited here.

## Site files

Training-only crawler disallows (GPTBot, ClaudeBot and the like) live in benjis-newwebsite PR #62 (training-crawler
block, terms clause), held for counsel review. Do not add or remove them in a post PR.
