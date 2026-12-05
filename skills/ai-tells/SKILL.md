---
name: ai-tells
description: Writer-facing guide to the ten AI-writing tells (A1 to A10) that fail a blog post at publish time, with a plain explanation, the exact FAIL trigger and a bad to good rewrite per brand for each one, plus a runner (check.mjs) that checks a draft .mdx, a plain text file or a page URL before handoff. Read it before drafting; run the runner on the draft before committing. Rewrites never add a fact.
---

# AI tells: write without them

Readers and search engines have learned the wording that AI-written prose leans on. A post that uses it reads as
generated, whatever its facts. The blog publisher treats every tell as a blocker: it runs these ten checks (A1 to
A10) with `blog-seo-aeo/check.mjs --ai-tells` and publishes only when all of them PASS. This guide lets you catch them
while you write, so the draft reaches the publisher clean.

The rules, word lists, phrases and thresholds live in one place, `skills/blog-seo-aeo/ai-tells.mjs` (the full A1
word list is `A1_WORDS`, the A2 phrase list is `A2_PHRASES`). This guide explains them; it does not copy the lists.

## Check a draft

```
node ~/.claude/skills/ai-tells/check.mjs <file.mdx|file.txt|url> [--brand <b>]
```

- `.mdx` or `.md`: the checks read `title`, `description`, `shortAnswer`, every `faq` question and answer, and the
  body without code blocks, inline code, HTML/JSX tags and link URLs (link text is kept), the same text the publisher
  checks.
- Any other file is read as plain text: the whole file, with `#`, `##` and `###` lines as headings.
- An `http://` or `https://` URL is fetched. The checks read the page's `<main>` (or `<body>`), with `h1` to `h3` as
  headings, and ignore scripts, styles and SVG.
- `--brand <b>` applies the brand profile's `ai_tells` keys (below). `--profile-json <file>` reads a profile JSON
  instead. With neither, no brand adjustments apply.

Output is one line per check (`PASS  A1 ...  [0]` or `FAIL  A4 ...  [1: "the matched words"]`), then
`ALL PASS (10 checks)` or `<n> FAIL (10 checks)`.

Exit codes: 0 means every check passed, 1 means at least one FAIL, and 2 means a usage or tooling error (unreadable
file, broken frontmatter YAML, a URL that fails or returns a non-2xx status, a bad profile value). A tooling error is
also reported to the pipeline's error channel.

## How to fix a tell

Rewrite the sentence in the brand's voice (`content/brands/<brand>/rules.md` and the profile's `tone_file`). Say the
same thing more plainly. Never add a fact, a number, a claim or a source to make a tell go away: every good version
below says no more than its bad version.

If a tell cannot be removed without changing the meaning or adding a fact, leave it, commit the draft and list the
rule ID and the snippet from the runner's output in your handoff report. The publisher will then hold the post and
report it.

Two optional keys in a brand's `profile.yml` adjust A1 and A2 for words the brand legitimately uses:

```yaml
ai_tells:
  extra_banned_words: [synergistic]   # added to the A1 list (whole word, case-insensitive)
  allow_words: [journey]              # removes a matching A1 word or A2 phrase
```

The examples use the two brands: `benjis` (office plant care) and `field-services` (Lobbyleaf, software for
interiorscaping businesses).

### A1 AI-favoured words

What it is: single words that AI-written text uses far more than people do, such as delve, robust, seamless,
pivotal, crucial, vital, enhance, leverage, streamline and journey.

Why readers notice: they sound like a brochure, carry little meaning and pile up in machine-written copy.

FAIL trigger: 1 or more hits (whole words, any case; a hyphen in a listed word also matches a space).

- benjis. Bad: "A robust watering schedule keeps office plants healthy." Good: "A steady watering schedule keeps
  office plants healthy."
- field-services. Bad: "Lobbyleaf helps you streamline technician routes." Good: "Lobbyleaf helps you organise
  technician routes."

### A2 Stock phrases

What it is: set phrases that fill space, such as "it's worth noting", "when it comes to", "in today's", "a wide
range of", "plays a key role", "more than just" and "navigate the".

Why readers notice: they delay the point, and readers skim past them.

FAIL trigger: 1 or more hits (straight and curly apostrophes count the same).

- benjis. Bad: "When it comes to winter, office plants need less water." Good: "In winter, office plants need less
  water."
- field-services. Bad: "It's worth noting that each site keeps its own visit notes." Good: "Each site keeps its own
  visit notes."

### A3 Negative parallelism

What it is: framing a point against something nobody said: "not just X", "not only X, but Y", "It's not X, it's Y",
a sentence opening "At the end of the day,", "whether you're X or Y", "not because X, but Y".

Why readers notice: it is the most recognisable AI rhythm, and it makes a plain point sound like a slogan.

FAIL trigger: 1 or more hits.

- benjis. Bad: "Brown tips are not just a watering problem; dry air plays a part too." Good: "Brown tips can come
  from watering, and dry air plays a part too."
- field-services. Bad: "Whether you're running ten technicians or fifty, routes change every week." Good: "Routes
  change every week, for ten technicians or fifty."

### A4 Trailing "-ing" commentary clauses

What it is: a comma, then a clause that comments on the sentence it ends: ", highlighting...", ", ensuring...",
", showcasing...", ", making it...", ", allowing you...".

Why readers notice: the clause tells the reader what to think of the sentence instead of adding information.

FAIL trigger: 1 or more hits.

- benjis. Bad: "The technician checks the soil on every visit, ensuring the plants get the right amount of water."
  Good: "The technician checks the soil on every visit so the plants get the right amount of water."
- field-services. Bad: "Visit notes sync to the account, making it easy for the office to answer a client." Good:
  "Visit notes sync to the account, so the office can answer a client."

### A5 Transition openers

What it is: a sentence that opens with "Additionally,", "Furthermore,", "Moreover,", "Ultimately,", "In addition,",
"Overall,", "Notably,", "Importantly,", "Consequently," or "Indeed,".

Why readers notice: essay connectors in a short blog post read as padding.

FAIL trigger: 1 or more sentences opening this way.

- benjis. Bad: "Moreover, a cold draft near a door can drop leaves." Good: "A cold draft near a door can also drop
  leaves."
- field-services. Bad: "Additionally, the client visit report lists every replacement." Good: "The client visit
  report also lists every replacement."

### A6 Lists of three

What it is: the "a, b and c" pattern. One is fine; AI text reaches for it in almost every paragraph.

Why readers notice: the rhythm repeats until every sentence sounds the same.

FAIL trigger: more than 8 per 1000 scanned words (in a post that scans 750 words, 7 or more FAIL).

- benjis. Bad: "Check light, water and humidity." Good: "Check light and water first, then humidity."
- field-services. Bad: "Track replacements, rotations and holiday displays in one place." Good: "Replacements and
  rotations live in one place, holiday displays too."

### A7 Emoji

What it is: any emoji in the scanned text.

Why readers notice: the brands' posts are plain prose; emoji read as chat or social copy.

FAIL trigger: 1 or more.

- benjis. Bad: "Water less in winter 🌿" Good: "Water less in winter."
- field-services. Bad: "Your routes are ready ✅" Good: "Your routes are ready."

### A8 Title Case headings

What it is: a heading with three or more words longer than three letters, every one of them capitalised.

Why readers notice: the brands write headings in sentence case; Title Case is a default of generated copy.

FAIL trigger: 1 or more such headings. Proper nouns are fine in sentence case.

- benjis. Bad: "## Why Do Office Plants Turn Brown In Winter?" Good: "## Why do office plants turn brown in winter?"
- field-services. Bad: "## How Should Technician Routes Handle Holiday Displays?" Good: "## How should technician
  routes handle holiday displays?"

### A9 "**Label:** text" bullet runs

What it is: bullets that each start with a bold label and a colon, such as `- **Light:** bright, indirect`.

Why readers notice: a run of them reads like a generated outline, not a post.

FAIL trigger: 4 or more such bullets in the body (on a page, `<li>` items that start with bold text ending in a
colon count too).

- benjis. Bad:
  ```
  - **Light:** bright, indirect
  - **Water:** once a week
  - **Humidity:** higher in winter
  - **Soil:** loose and well drained
  ```
  Good:
  ```
  - Bright, indirect light
  - Water once a week
  - Higher humidity in winter
  - Loose, well-drained soil
  ```
- field-services. Bad:
  ```
  - **Accounts:** one per client business
  - **Sites:** one per location
  - **Visits:** on a recurring schedule
  - **Reports:** sent after each visit
  ```
  Good:
  ```
  - One account per client business
  - One site per location
  - Visits on a recurring schedule
  - A report sent after each visit
  ```

### A10 Em and en dashes

What it is: the em dash (—) and the en dash (–), counted together across the scanned text. On a page, a dash written
as an HTML entity (`&mdash;`, `&ndash;` or the numeric form) counts too.

Why readers notice: AI text leans on dashes to bolt one clause onto another.

FAIL trigger: 2 or more. One is allowed. Hyphens do not count.

The publisher also runs two stricter dash checks that this runner does not: blog-seo-aeo C5 (at most one em or en
dash in the whole file, code blocks and frontmatter comments included) and F10 (none in the frontmatter text). So keep
dashes out of the frontmatter, and keep the whole file to one.

- benjis. Bad: "Office plants need less water in winter — brown tips can come from watering — and dry air plays a part
  too." Good: "Office plants need less water in winter. Brown tips can come from watering, and dry air plays a part
  too."
- field-services. Bad: "Each site keeps its own visit notes – they sync to the account – so the office can answer a
  client." Good: "Each site keeps its own visit notes. They sync to the account, so the office can answer a client."
