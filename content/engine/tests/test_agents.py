"""AC 2.3 / 2.4: brand rules removed from the blog agents now live in the benjis profile or rules file."""
import re, sys, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from helpers import BRANDS, REPO, TESTS  # noqa: E402

PRE = TESTS / "fixtures/pre-873"
AGENTS = ("blog-writer.md", "blog-publisher.md")
TOP = ("Load the brand profile: `content/engine/profile.py <brand>` and `content/brands/<brand>/rules.md`; "
       "the brand comes from the run prompt")
BRAND_WORDS = re.compile(r"benji|toronto|vancouver|madrid|newwebsite|1LjioGV48XSVPXTtvBET3|40\+ years|500\+|"
                         r"care visit|refresh visit|Talk to", re.I)

# Every pre-#873 agent line that names a brand rule: (agent, a phrase of the removed line,
# where the rule lives now, a phrase that must be there). The PR body carries the same table.
INVENTORY = [
    ("blog-writer.md", "description: Writes one Benji's blog post", "profile.yml", "display_name: \"Benji's\""),
    ("blog-writer.md", "Toronto and GTA, Vancouver new in 2026", "rules.md", "Toronto and the GTA, Vancouver new in 2026"),
    ("blog-writer.md", "Benji's angle", "rules.md", "Benji's angle"),
    ("blog-writer.md", "`benjis-content-engine/docs/research/seed-insights.md`", "profile.yml",
     "seed_file: benjis-content-engine/docs/research/seed-insights.md"),
    ("blog-writer.md", "`benjis-content-engine/docs/brand/tone-of-voice.md`", "profile.yml",
     "tone_file: benjis-content-engine/docs/brand/tone-of-voice.md"),
    ("blog-writer.md", "`benjis-newwebsite/.claude/rules/blog-content.md`", "profile.yml",
     "site_rules_file: benjis-newwebsite/.claude/rules/blog-content.md"),
    ("blog-writer.md", "`benjis-newwebsite/content/blog/`", "profile.yml", "posts_dir: content/blog"),
    ("blog-writer.md", "Benji's own service experience", "rules.md", "Benji's own service experience"),
    ("blog-writer.md", "Live plants get \"care visits\"; artificial plants get \"refresh visits\"", "rules.md",
     "Live plants get \"care visits\"; artificial plants get \"refresh visits\""),
    ("blog-writer.md", "Artificial plants and green walls: Toronto-only", "rules.md",
     "Artificial plants and green walls: Toronto-only; no fire-rated, certified, or UV-protected claims"),
    ("blog-writer.md", "only \"40+ years in business\" and \"500+ spaces serviced\"", "rules.md",
     "only \"40+ years in business\" and \"500+ spaces serviced\""),
    ("blog-writer.md", "Pick the one live page on benjis.com", "profile.yml", "service_links:"),
    ("blog-writer.md", "`/green-walls-toronto`, `/artificial-plants-toronto`", "profile.yml", "- /artificial-plants-toronto"),
    ("blog-writer.md", "Artificial plants and green walls: only link the Toronto pages", "rules.md",
     "only link the Toronto pages"),
    ("blog-writer.md", "says how Benji's team helps", "rules.md", "how Benji's team helps"),
    ("blog-writer.md", "`[Talk to Benji's about plant maintenance →](/services/plant-maintenance)`", "profile.yml",
     "label: \"Talk to Benji's about [service] →\""),
    ("blog-writer.md", "\"40+ years\" and \"500+ spaces serviced\" only as credentials", "rules.md",
     "only \"40+ years in business\" and \"500+ spaces serviced\""),
    ("blog-writer.md", "Write the draft to `benjis-newwebsite/content/blog/<slug>.mdx`", "profile.yml",
     "clone: ~/dev/benjis-newwebsite"),
    ("blog-writer.md", "today's date (Vancouver timezone)", "profile.yml", "post_date: America/Vancouver"),
    ("blog-publisher.md", "--repo jpmoya/benjis-newwebsite", "profile.yml", "repo: Benjis-Plants/benjis-newwebsite"),
    ("blog-publisher.md", "The only agent that prepares Benji's blog content", "profile.yml", "display_name: \"Benji's\""),
    ("blog-publisher.md", "Benji's photos first, then free Unsplash", "profile.yml", "stock_policy: unsplash-fallback"),
    ("blog-publisher.md", "The closing line is one `Talk to Benji's about [service] →`", "profile.yml",
     "label: \"Talk to Benji's about [service] →\""),
    ("blog-publisher.md", "Benji's photos come first. Unsplash is allowed under this rule only.", "profile.yml",
     "hero: brand-photos-first"),
    ("blog-publisher.md", "Stock is never presented as Benji's work, sites or clients.", "rules.md",
     "Stock is never presented as Benji's work, sites or clients"),
    ("blog-publisher.md", "`# hero: <benjis-drive:FILE_ID", "rules.md", "benjis-drive:FILE_ID"),
    ("blog-publisher.md", "read their source from the Unsplash credit line in the body (stock) or treat them as Benji's",
     "rules.md", "treat them as Benji's"),
    ("blog-publisher.md", "Quarter = calendar quarter of the post's `date` (Vancouver timezone)", "profile.yml",
     "post_date: America/Vancouver"),
    ("blog-publisher.md", "Drive folder `1LjioGV48XSVPXTtvBET3-fZyCHsISPzg`", "profile.yml",
     "drive_folder_id: 1LjioGV48XSVPXTtvBET3-fZyCHsISPzg"),
    ("blog-publisher.md", "relevance is at least 0.60 for a service post", "profile.yml", "own_photo_service_post: 0.60"),
    ("blog-publisher.md", "at least 0.70 for a seasonal or educational post", "profile.yml", "own_photo_other_post: 0.70"),
    ("blog-publisher.md", "stock share this quarter is under 40%", "profile.yml", "stock_max_quarter_share: 0.40"),
    ("blog-publisher.md", "an Unsplash candidate with relevance at least 0.75", "profile.yml", "stock: 0.75"),
    ("blog-publisher.md", "Benji's photos: download with `download_file_content`", "rules.md",
     "Brand photos: download with `download_file_content`"),
    ("blog-publisher.md", "scenes that are Toronto-neutral", "rules.md", "Toronto-neutral (no recognizable city landmark or skyline)"),
    ("blog-publisher.md", "Alt text must never mention Benji's, a client, Toronto, Vancouver or \"our\"", "profile.yml",
     "banned_words: [\"benji's\", \"benjis\", \"our\", \"toronto\", \"vancouver\"]"),
    ("blog-publisher.md", "Confirm `date` is today or earlier (Vancouver timezone)", "profile.yml",
     "post_date: America/Vancouver"),
    ("blog-publisher.md", "https://www.benjis.com<path>", "profile.yml", "domain: https://www.benjis.com"),
    ("blog-publisher.md", "no artificial-plant claims outside Toronto", "rules.md", "no artificial-plant claims outside Toronto"),
    ("blog-publisher.md", "into `main` in `benjis-newwebsite`", "profile.yml", "repo: Benjis-Plants/benjis-newwebsite"),
    ("blog-publisher.md", "https://www.benjis.com/blog/<slug>", "profile.yml", "blog_path: /blog"),
    ("blog-publisher.md", "the macOS Keychain (`buffer-benjis`)", "profile.yml", "token_keychain: buffer-benjis"),
    ("blog-publisher.md", "Draft per connected channel (Facebook, LinkedIn, Instagram)", "profile.yml", "- service: instagram"),
    ("blog-publisher.md", "Slots, both at 16:00 Europe/Madrid", "profile.yml", "time: \"16:00\""),
    ("blog-publisher.md", "Slots, both at 16:00 Europe/Madrid", "profile.yml", "social: Europe/Madrid"),
    ("blog-publisher.md", "on the Europe/Madrid calendar", "profile.yml", "social: Europe/Madrid"),
    ("blog-publisher.md", "Extract 1: go-live day + 1 day", "profile.yml", "extract_1_days_after_go_live: 1"),
    ("blog-publisher.md", "the next Friday strictly after extract 1's date", "profile.yml", "extract_2_weekday: 5"),
    ("blog-publisher.md", "The URL is `https://www.benjis.com/images/blog/<slug>.jpg`", "profile.yml",
     "images_dir: public/images/blog"),
    ("blog-publisher.md", "Instagram rejects text-only posts", "profile.yml", "requires_image: true"),
    ("blog-publisher.md", "`pipeline/state/scheduled-social.json` in benjis-content-engine", "profile.yml",
     "dir: ~/dev/benjis-content-engine/pipeline/state"),
    ("blog-publisher.md", "Stock is never presented as Benji's work, sites or clients, and never used on case-study",
     "rules.md", "never used on case-study or portfolio pages"),
    ("blog-publisher.md", "`benjis-newwebsite/.claude/rules/blog-content.md` says \"never stock\"", "rules.md",
     "says \"never stock\""),
]


class AgentProfileTests(unittest.TestCase):
    def test_agents_load_the_profile_at_the_top(self):  # AC 2.4
        for a in AGENTS:
            body = (REPO / "agents" / a).read_text().split("\n---\n", 1)[1]
            first_para = [p for p in body.split("\n\n") if p.strip() and not p.strip().startswith("#")][0]
            self.assertIn(TOP, first_para, a)

    def test_every_removed_brand_line_is_inventoried(self):  # AC 2.3: nothing branded dropped silently
        for a in AGENTS:
            now = (REPO / "agents" / a).read_text()
            removed = [l for l in (PRE / a).read_text().splitlines() if l.strip() and l not in now]
            branded = [l for l in removed if BRAND_WORDS.search(l)]
            for line in branded:
                hits = [i for i in INVENTORY if i[0] == a and i[1] in line]
                self.assertTrue(hits, f"{a}: removed brand line has no inventory row: {line[:120]}")

    def test_inventory_rules_exist_in_their_new_home(self):
        files = {"profile.yml": (BRANDS / "benjis/profile.yml").read_text(),
                 "rules.md": (BRANDS / "benjis/rules.md").read_text()}
        for agent, old, where, needle in INVENTORY:
            self.assertIn(old, (PRE / agent).read_text(), f"inventory phrase not in the pre-#873 {agent}: {old}")
            self.assertNotIn(old, (REPO / "agents" / agent).read_text(), f"still in {agent}: {old}")
            self.assertIn(needle, files[where], f"{old!r} -> {where} should hold {needle!r}")

    def test_agents_reference_profile_fields(self):
        w = (REPO / "agents/blog-writer.md").read_text()
        p = (REPO / "agents/blog-publisher.md").read_text()
        for field in ("service_links", "cta.label", "tone_file", "seed_file", "site_rules_file", "timezones.post_date"):
            self.assertIn(field, w, field)
        for field in ("photos.drive_folder_id", "photos.stock_policy", "buffer.token_keychain", "buffer.slots",
                      "timezones.social", "domain", "alt_text.banned_words", "requires_image"):
            self.assertIn(field, p, field)


if __name__ == "__main__":
    unittest.main()
