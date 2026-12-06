---
name: help-guide-writing
description: Write or update the in-app user help guides (docs/user-guide/ in the ops tool, app/docs/user-guide/ in the sales tool), including their screenshots, in plain short language. Use when a PR's "User-facing change" is not none in a repo with a user-guide folder, when asked to write, update or fix help text or a help guide, or when reviewing guide text.
---

# Help Guide Writing

Staff read the guides at `/help`, and the help assistant answers from the same files. A guide that is wrong or wordy is worse than none. Keep them current, short and plain.

## When a guide update is needed

All of these are true:
- the repo has a user-guide folder (ops tool `docs/user-guide/`, sales tool `app/docs/user-guide/`; other repos: skip this skill);
- the PR's `## User-facing change` is a sentence, not `none`;
- the PR's base is `staging` (not `main`), its `Announce:` is not `when-enabled` and its branch is not `release/auto-*` (both repos' checks exempt these).

Then update the affected guide in the same PR, or put one line under the PR's `## Help guides` section: `Help: no change — <reason, 10+ characters>` (e.g. `Help: no change — fixes a crash, the steps in the guide are unchanged`). The repo's check only warns; the code-reviewer fails the PR.

**Find the affected guide.** One guide per screen or task area, named by slug: `grep -rli "<screen or button name>" <user-guide folder>` and read the guide's headings. Ops technician-app pages live in `docs/user-guide/tech/`. If no guide covers a new screen, add a section to the closest guide; a new guide file also needs a screenshot and a guard-test update (see below).

## Before editing, read the repo's own rules

| | Ops tool | Sales tool |
|---|---|---|
| Guides | `docs/user-guide/*.md`, tech app `docs/user-guide/tech/*.md` | `app/docs/user-guide/*.md` |
| Process doc | `docs/HELP_GUIDES.md` | `docs/ci-and-release.md` ("Help guides check and screenshots") |
| Screenshot manifest | `e2e/help-shots/manifest.ts` (`HELP_SHOTS`, `TECH_HELP_SHOTS`) | `app/e2e/help-shots/manifest.ts` |
| Guard tests | `src/lib/help/realGuides.test.ts`, `helpShots.test.ts`, the rest of `src/lib/help/*.test.ts` | `app/tests/lib/help-corpus.test.ts`, `app/tests/lib/help-shots/crosscheck.test.ts` |

These paths are today's. If one has moved, trust the repo's manifest and process doc over this table.

## Writing rules

1. **Task-first headings:** "How to reschedule a visit", not "Rescheduling functionality".
2. **Lead with the outcome:** one sentence on what the reader gets, then the steps.
3. **Numbered steps, one action each.** "Click **Save**." is a step; "Click Save, then check the board and email the Contact" is three.
4. **Second person, short sentences.** "You", present tense, about 15 words or fewer.
5. **Plain words** a non-technical office manager understands. Use the app's terms: a Customer pays, a Company receives service, a Contact is a person (the ops tool's tests fail on the old word).
6. **Bold the exact on-screen label** of every button, field, tab and menu: **Save 3 Changes**, **Site Details**. Copy it from the code or screen, never paraphrase.
7. **No code, table, column, component, route or file names.** The guard tests reject some; the reader cannot use any of them.
8. **Cut words.** Delete history ("previously", "as of v1.7", "now"), repeated caveats and anything the screen already says. Prefer one clear sentence to three careful ones.
9. **Say what changed by editing the existing text.** Rewrite the step that changed; never append a "Note: this changed" paragraph.
10. **One screenshot per key screen, not per step.**

Guard tests pin some exact phrases (ops has dozens of guide tests in `src/lib/help/`; sales pins "click any picture to see it full size"). When you cut or reword, run the whole guard set and keep pinned phrases.

## Screenshots

Images live at `images/<slug>/<kebab-name>.png` next to the guides (ops tech: `docs/user-guide/tech/images/<slug>/`). Reference them as `![Alt text describing what the screen shows](images/<slug>/<name>.png)`.

- **Every image needs alt text** (empty alt fails the guard): say what the screen shows, e.g. "The weekly board with three visits on Monday".
- **Demo/seed data only, never production data.** Screenshots come from the throwaway local (hermetic) stack and its fictional seed (`e2e/help-shots/seed.ts`, sales `app/e2e/help-shots/seed.ts`). Never capture staging or production screens, and never paste in a real Customer, Company or Contact name.
- **Existing screenshot, screen changed:** do nothing. The `help-screenshots` workflow recaptures every manifest image after each production release and opens a bot PR.
- **New screenshot:** add a manifest entry `{ slug, path, filename }` and the matching `![...]` line, then capture the PNG the way `.github/workflows/help-screenshots.yml` does: start the hermetic stack (`scripts/hermetic-up.sh`), run the seed, then `npx playwright test --config e2e/help-shots/playwright.config.ts --update-snapshots=changed` (sales: all from `app/`). The guard checks the file exists, is under 300 KB and is referenced by a guide (no orphans).
  - Ops: exactly one manifest entry per guide (`helpShots.test.ts`), so a new image means a new guide; otherwise keep the guide's one screenshot.
  - Sales: several per guide are allowed, at most 20 in total; every image reference needs a manifest entry and vice versa (`crosscheck.test.ts`).
  - If you cannot run the hermetic stack (no Docker), do not add the image reference. Write the text, keep the existing screenshot, and say so in the PR.

## Videos

Never create, edit or delete Scribe video records. Videos are database rows that JP and admins manage, not part of the markdown.

## Before you finish

Run the repo's guide guard tests and read the output:
- Ops: `npx vitest run src/lib/help/` (includes `src/lib/help/realGuides.test.ts` and `helpShots.test.ts`)
- Sales: `cd app && npx vitest run tests/lib/help` (includes `app/tests/lib/help-corpus.test.ts`, `help-guide-images.test.ts` and `help-shots/`)

## Example

Before:

> ## Rescheduling functionality
> The scheduling board now supports drag-and-drop rescheduling (added in #3120). Previously you had to open the visit dialog. When you drag a VisitCard to another day column the change is staged in pendingChanges and is not persisted until you use the save button, after which technicians will be notified by email of the changes to their schedule, as long as the save was successful.

After:

> ## How to move a visit to another day
> Move a visit without opening it. Technicians get an email once you save.
> 1. Drag the visit card to the new day.
> 2. Move any other visits you need to.
> 3. Click **Save 2 Changes** (the number counts your moves).
>
> To cancel your moves before saving, click **Undo**.
