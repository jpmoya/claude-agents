# Benji's Field Services: brand rules for the blog engine (skeleton, profile disabled)

The blog-writer and blog-publisher agents load this file with `content/engine/profile.py field-services`. Derived from
`benjis-field-services/docs/brand-voice.md`, `landing-page.md` and `docs/media-strategy.md`. The profile stays
disabled until JP enables it; the first 3 posts are then held for his review (`held_review_posts: 3`).

## Who we write for

Owners and ops leads of recurring-visit service companies (plant care, cleaning, landscaping, pest control and the
like): scheduling, crews, quoting to contract, customer portals, and how Benji's runs its own company on the software.

## Voice

- Confident, warm, practical; short plain sentences. State what the product does plainly. No hype and no stock SaaS
  superlatives ("best-in-class", "revolutionary", "game-changing").
- Dry, understated humour is allowed in objection-handling copy, never about the customer.
- The credibility line is the fact that we built it running a real business: "we run our own company on it". Let that
  do the work instead of adjectives.

## Vocabulary

- Say "visit", never "job" (a recurring visit is the unit of work: visit, visit plan, visit notes).
- Say "technician" or "crew", "customer", "contract".

## Claims

- Proof allowed: "we run our own company on it" (Benji's Plants, every sales rep, ops manager and technician, every
  week). No customer logos, customer names, testimonials or metrics until JP clears them.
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
