---
name: green-building-plants-writing
description: How to write a blog post, article or white paper about WELL, Fitwel or LEED and plants in buildings (interior plants, green walls, patios and terraces, green roofs) for a brand profile, accurately and within the brand's claim rules. Covers the hard claim rules, "may" versus "does" wording, how to describe what the certification body decides, required structure, the FAQ pattern and the pre-handoff checks. Use with the knowledge base in content/knowledge/green-building-plants/ before drafting any post on green-building certifications and plants.
---

# Writing about green-building certifications and plants

The facts live in `content/knowledge/green-building-plants/` (in the claude-agents checkout). This skill is how to
write with them. Read `index.md` there first, then the application file for the topic and the certification file for
every standard you name. The writer's handoff contract is in that folder's `handoff.md`.

Also read before drafting: the brand's `rules.md` and tone file, the site rules (profile `site_rules_file`),
`~/.claude/skills/ai-tells/SKILL.md` (wording the publisher fails), and the copy and frontmatter checks in
`~/.claude/skills/blog-seo-aeo/SKILL.md` (Phase A: C1 to C7, F1 to F10). The publisher runs both.

## 1. Hard claim rules (Benji's; other brands: their rules.md decides)

These come from `content/brands/benjis/rules.md` and the site's blog rules. Where this skill and rules.md disagree,
rules.md wins.

- **No certification claims for the brand.** Never say or imply Benji's (or a client, or a project) is certified,
  compliant, accredited, a WELL AP, a Fitwel Ambassador, an IWBI or USGBC member, or that it "gets you certified",
  "earns points" or "guarantees credit". The only company credentials are "40+ years in business" and "500+ spaces
  serviced", used as credentials, never as a promise.
- **No prices, ROI or speed promises.** No certification fees, plant costs, payback, rent premiums, productivity or
  absenteeism gains, install or review timelines, "cheap", "affordable" or "discount".
- **No medical or health-outcome claims.** Do not repeat IWBI's or Fitwel's health rationale as a promise ("plants
  reduce stress", "cleaner air"). Describe what the standard asks for, not what it says the benefit is.
- **Every number needs a source.** Each threshold (12 in, 42 in, 60%, 20 ft, 75%, 33 ft, 5%, 70%, point values,
  bylaw percentages) is cited to the official source listed in `sources.md`, with the version. No number from memory,
  from a vendor, or from Ambius. Ambius material is third-party context only: never quote it, cite it or use its
  statistics.
- **Artificial plants and green walls are Toronto-only** (rules.md: "Artificial plants and green walls:
  Toronto-only"). Do not write about either for Vancouver. Link only `/green-walls-toronto` and
  `/services/artificial-plants` for them. Never claim artificial pieces are fire-rated, certified or UV-protected, and
  never frame artificial plants as a fallback or lesser option.
- **Care is optional.** Live plants get "care visits", artificial plants get "refresh visits". Never say care
  visits secure or keep a credit.
- **Client names never in body copy**; attribute by role and company type. No client photos; the publisher picks the
  hero under the brand's photo rule.
- **No em dashes** in Benji's copy (JP's rule; the checker fails a second one anyway). Use a full stop or a comma.
- **Services the brand does not offer.** Benji's has no green roof service in its service links. A green roof post
  explains the standards and city rules; it never implies Benji's builds or maintains green roofs.

## 2. "May" versus "does"

Match the verb to what the official text says.

| The source says | Write | Example |
|---|---|---|
| Names plants as a qualifying element with a threshold | "asks for", "counts", "qualifies when" plus the threshold | "Fitwel's v3 workplace scorecard counts an indoor plant at least 12 inches tall, including the pot, visible at 42 inches." |
| Names plants as one option among others | "one way to", "is one of" | "Plants are one of three options in WELL v2's M02.1, with water and nature views." |
| Allows a category plants fall into, without naming them (a terrace as "outdoor space", a green wall as a "vegetated structure", plants in "biophilic design") | "may count", "can support", "a design using plants could meet" and say the reviewer decides | "A planted terrace may count as outdoor space for WELL's M09.2; the project's WELL review decides." |
| Silent (artificial plants in Fitwel, M09.1; green walls in LEED IEQ) | "the published text does not address" | "Fitwel's published guidance does not say whether artificial plants qualify." |
| Marked UNVERIFIED in the knowledge base | Leave it out | |
| A vendor or competitor claim | Leave it out, or say a claim is common and the standard's text does not support it | "The S05 sound feature sets ratings for ceilings and walls; it does not mention plants." |

Never "WELL requires plants", "Fitwel requires plants" or "plants earn LEED points". Never state a point value as what
a project "will get".

Always name the version: "Fitwel v3", "WELL v2 (Q2 2025 version)", "LEED v4.1" or "LEED v5". One WELL is a draft as
of the check date; describe it only as "IWBI has proposed", with the date.

## 3. How to describe what the certification body decides

- The project team (owner, consultant, design team) documents the work; the certification body reviews it and decides.
- Fitwel: "Fitwel's certification reviewers decide whether a strategy is met." WELL: "IWBI's review decides whether a
  feature is met." LEED: "the project documents the credit and the certification review decides (GBCI, or CaGBC in
  Canada)."
- Point readers to their own scorecard and consultant: "Confirm the version and scorecard your project is using
  before ordering anything." Fitwel itself says its digital scorecard is the authority.
- The brand's role, in what the team does: plan placement around the criteria the project targets, install, check
  heights and sightlines, optional care visits. Not: "we make sure you pass", "certification-ready", "compliant
  plants".

## 4. Required structure

Follow `handoff.md` and the site rules. For this topic:

1. **Opening (no heading):** a moment in a building. A planning meeting, a facilities manager walking a floor with a
   tape measure, a terrace that sits empty. Never a definition, never a statistic.
2. **4 to 6 `##` sections, each a question** whose first sentence answers it directly ("Yes." "No." "Partly." or the
   number). Typical set:
   - Does [standard] count [application]?
   - What does [standard] ask for? (thresholds, version, feature or credit name, with source links)
   - How do placement and coverage work? (the practical part; one list)
   - What doesn't count, or what the standard doesn't say? (limits, artificial plants, the reviewer decides)
   - How [brand]'s team helps (last section; rules.md wording; CTA line in the profile's `cta.label` style)
3. **At least one list** and at least one internal link besides the CTA.
4. **Sources** at the end: each official source with its URL, version and the date it was checked.

One standard per post is easier to keep accurate at 600 words. If a post compares standards, use a short table or list
and say each one measures differently (Fitwel counts floor area, WELL M09.1 counts seats).

For a longer article or white paper: the same rules, plus one section per standard and one per application, a
version and date line under each table, and a "What this paper does not cover" note listing the UNVERIFIED items.

## 5. FAQ pattern

- 2 or 3 `faq` items, each a question a buyer types ("Do artificial plants count for WELL?", "How tall does a plant
  need to be for Fitwel?", "Does a green roof earn LEED points?").
- Each answer restates a sentence already in the body, with its version, and keeps the body's caveats. No new fact, no
  new number.
- Good answer shape: direct answer, the rule with version, who decides. Example: "Partly. WELL v2's M02 FAQ allows
  artificial plants for natural patterns and shapes, but says plants used as the plant option must be live. IWBI's
  review decides."
- `shortAnswer`: 2 or 3 sentences, at most 320 characters, answering the title question from the body.

## 6. Before handoff

Check every item; fix or drop the sentence if one fails.

- [ ] Every requirement names its standard, version and feature or credit, and links a source from `sources.md` that
      the publisher can open (Fitwel Help Center API URL, WELL v2-api URL, usgbc.org PDF).
- [ ] Every number matches the knowledge base or a source read this run. If a live source disagrees with the
      knowledge base, use the live source, cite it, and say so in the draft notes.
- [ ] No UNVERIFIED item stated as fact; no Ambius or vendor claim used.
- [ ] "May" and "does" match the table in section 2.
- [ ] No certification, compliance, credential, point or outcome claim for the brand or a client.
- [ ] No prices, fees, ROI, timelines, health or productivity claims.
- [ ] Green walls and artificial plants: Toronto context only; only the Toronto pages linked.
- [ ] Bylaws (Toronto Chapter 492, Toronto Green Standard) kept separate from certification credits, with dates.
- [ ] Care described as optional.
- [ ] No em dashes; `node ~/.claude/skills/ai-tells/check.mjs <draft> --brand <brand>` exits 0.
- [ ] Frontmatter keys, `shortAnswer` and `faq` as in `handoff.md`; draft notes list the knowledge files used.
- [ ] If the knowledge base's check date is more than about three months old, the quoted numbers were re-checked
      against the live source.
