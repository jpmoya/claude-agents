# CrewHero: brand rules for the blog engine (profile disabled)

The blog-writer and blog-publisher agents load this file with `content/engine/profile.py field-services` (the brand
key stays `field-services`; the brand is CrewHero, https://gocrewhero.com). Derived from
`benjis-field-services/docs/brand-voice.md`, `landing-page.md`, `docs/media-strategy.md`, `public/llms.txt` and the
live site copy. The profile stays disabled until JP enables it; the first 3 posts are then held for his review
(`held_review_posts: 3`).

## Who we write for

Owners and ops leads of recurring-visit service companies (plant care, cleaning, landscaping, pest control and the
like): scheduling, crews, quoting to contract, customer portals, and how a real plant care business runs its own
company on the software.

## Voice

- The voice follows Benji's tone guide (profile `tone_file`; JP 2026-12-02: same tone as Benji's), adapted to an
  operator audience: owners and ops leads running crews, not office managers buying plant care.
- Confident, warm, practical; short plain sentences. State what the product does plainly. No hype and no stock SaaS
  superlatives ("best-in-class", "revolutionary", "game-changing").
- Dry, understated humour is allowed in objection-handling copy, never about the customer.
- The credibility line is the fact that it was built running a real plant care business and is "in daily production
  use on that business's own sales, operations and technician teams" (gocrewhero.com/llms.txt). Let that do the work
  instead of adjectives.

## Vocabulary

- Say "visit", never "job" (a recurring visit is the unit of work: visit, visit plan, visit notes).
- Say "technician" or "crew", "customer", "contract".
- The product is "CrewHero" (one word). The company that built it is "a real plant care business"; never name
  Benji's or Benji's Plants in a post (gocrewhero.com does not).

## Claims

- Proof allowed: built running a real plant care business, "in daily production use on that business's own sales,
  operations and technician teams" (every sales rep, every ops manager, every technician, every week). No customer
  logos, customer names, testimonials or metrics until JP clears them.
- No dollar figures, prices or ROI numbers. No speed, guarantee, certification or compliance claims.
- Never name a competitor unfavourably; compare on what the product does, from public sources only.

## Hero image (profile `photos`: product-screenshots-demo-data-only, no stock)

- Heroes are product screenshots captured on seeded demo data only: never real customer names, addresses,
  technician names, dollar figures or site photos inside a screenshot.
- No stock photography and no generated people. If no suitable screenshot exists, hold the post.
- Alt text describes the screen shown (`alt_text.banned_words` applies).

## Closing section

- The last `##` section says how the software handles the problem the post discusses, in what it does.
- It ends with exactly `[Book a demo →](/demo)` (`cta`).
