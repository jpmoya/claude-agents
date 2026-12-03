# Lobbyleaf: brand rules for the blog engine (profile disabled)

The blog-writer and blog-publisher agents load this file with `content/engine/profile.py field-services` (the brand
key stays `field-services`; the brand is Lobbyleaf, https://lobbyleaf.com). Derived from the site's
`src/lib/llms.ts` (served as lobbyleaf.com/llms.txt), `docs/brand-voice.md`, `docs/media-strategy.md` and the live
page copy after the rename and repositioning (Benjis-Plants/benjis-field-services#39). The site's `landing-page.md` and
`docs/copy/*.md` predate the repositioning; do not take audience or vocabulary from them. The profile stays disabled
until JP enables it; the first 3 posts are then held for his review (`held_review_posts: 3`).

## Who we write for

Owners and ops leads of interior plant maintenance companies (interiorscapers): the businesses that look after plants
in offices, lobbies, hotels and malls on a recurring care schedule. Topics: plant care visits and technician routes,
accounts and sites, quoting by placement, plant replacements and guarantees, rotations, seasonal and holiday displays,
client visit reports, and how a real interior plant company runs its own business on the software.

Do not write for, or frame posts around, landscaping, cleaning, pest control, pool or other generic "field service"
or "recurring-visit" businesses. Compare with them only when the point is why interior plant work is different.

## Voice

- The voice follows Benji's tone guide (profile `tone_file`; JP 2026-12-02: same tone as Benji's), adapted to an
  operator audience: owners and ops leads running technicians and accounts, not office managers buying plant care.
- Confident, warm, practical; short plain sentences. State what the product does plainly. No hype and no stock SaaS
  superlatives ("best-in-class", "revolutionary", "game-changing").
- Dry, understated humour is allowed in objection-handling copy, never about the customer.
- The credibility line is the fact that it was built running a real interior plant company and is "in daily
  production use on that business's own sales, operations and technician teams" (lobbyleaf.com/llms.txt). Let that
  do the work instead of adjectives.

## Vocabulary

- Say "care visit" or "plant care visit", never "job" (a recurring care visit is the unit of work: care visit, visit
  plan, visit notes).
- Say "technician" (not "crew"), "account" for the client business and "site" for each location it has, "contract".
- Name the work in the trade's own terms: "replacement" (a plant swapped out, under guarantee or not), "rotation"
  (plants moved in and out on a schedule), "seasonal display" or "holiday display", "client visit report" (what the
  client sees after a visit).
- The product is "Lobbyleaf" (one word, capital L only). Never write "CrewHero" or "Crew Hero" (the old name) anywhere
  in a post. The company that built it is "a real interior plant company"; never name Benji's or Benji's Plants in a
  post (lobbyleaf.com does not).

## Claims

- Proof allowed: built running a real interior plant company, "in daily production use on that business's own sales,
  operations and technician teams" (every sales rep, every ops manager, every technician, every week). No customer
  logos, customer names, testimonials or metrics until JP clears them.
- Live vs roadmap follows the site: client-facing visit photos and notes are roadmap there, so a post never presents
  them as live. When a post mentions a roadmap item, it says so.
- No dollar figures, prices or ROI numbers. No speed, guarantee, certification or compliance claims about the
  software (a plant company's own replacement guarantee is a topic, not a product claim).
- Never name a competitor unfavourably; compare on what the product does, from public sources only.

## Hero image (profile `photos`: product-screenshots-demo-data-only, no stock)

- Heroes are product screenshots captured on seeded demo data only: never real customer names, addresses,
  technician names, dollar figures or site photos inside a screenshot.
- No stock photography and no generated people. If no suitable screenshot exists, hold the post.
- Alt text describes the screen shown (`alt_text.banned_words` applies, including the brand name).

## Closing section

- The last `##` section says how the software handles the problem the post discusses, in what it does.
- It ends with exactly `[Book a demo →](/demo)` (`cta`).
