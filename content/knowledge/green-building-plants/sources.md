# Sources

Every source below was checked on 2026-12-11 unless a row says otherwise. "200" means it was read; other codes say
what blocked it. When a post cites one of these, link the URL in the "Cite" column (the one a checker can open).
Re-check a source before publishing if this file is more than about three months old: all three standards revise
their text.

## Fitwel (Center for Active Design)

Help Center HTML pages (`https://helpcenter.fitwel.org/hc/en-us/articles/<id>`) return 403 to automation. The API
copy (`https://helpcenter.fitwel.org/api/v2/help_center/en-us/articles/<id>.json`) returns 200 with curl's default
user agent (a browser user agent got 403). Cite the API URL in posts; the publisher can open it.

| ID | Article id | What it supports | Article updated | Access |
|---|---|---|---|---|
| F1 | 12913200743316 | v3 Workplace "07. Workspaces - Views of Nature": the three options, 12 in plant, 42 in sightline, 60% within 20 ft, green wall, education | 2026-02-26 | API 200, HTML 403 |
| F2 | 13570702487060 | v3 Retail Views of Nature | 2026-02-26 | API 200 |
| F3 | 14203516596116 | v3 Senior Housing Views of Nature | 2026-02-26 | API 200 |
| F4 | 13655313899540 | v3 Multifamily Views of Nature (no education component) | 2026-04-03 | API 200 |
| F5 | 39302976631188 | v3 Low-Rise Residential "08. Shared Space - Views of Nature" | 2025-07-16 | API 200 |
| F6 | 12893843537556 | Outdoor Space and Amenities (park, plaza, rooftop, patio; amenity list without plants) | 2025-01-31 | API 200 |
| F7 | 12893926014484 | Restorative Garden (vegetation, dense landscaping, 800 m) | 2025-01-24 | API 200 |
| F8 | 12856111264148 | Fruit or Vegetable Garden (32 sq ft, plant counts, hydroponic partial) | 2025-02-05 | API 200 |
| F9 | 12894028540052 | Heat Island Mitigation (green roofs, green walls; Option 3 credit-level inconsistency) | 2026-02-23 | API 200 |
| F10 | 12894108198292 | Main Building Entrance ("street trees and/or planters") | 2025-02-05 | API 200 |
| F11 | 12913544274836 | Support Biodiversity (native plants) | 2026-02-24 | API 200 |
| F12 | 14200769743764, 14205535776020, 14205260895252, 14401375078420, 14205098246548 | Senior Housing Therapeutic Garden, Indoor Walking Path, Corridor Design; Wayfinding; Room Design Features | 2025-02-04 and later | API 200 |
| F13 | 14321080008340 | Community Site Natural Elements ("living walls") | 2025-01-31 | API 200 |
| F14 | 48818853118612 | v2.1 still available for eligible projects | 2026-05-06 | API 200 |
| F15 | 13615349883924 | v3 global launch June 4, 2024 | 2024-12-13 | API 200 |
| F16 | 32890317584532 | v3 change logs | 2026-03-03 | API 200 |
| F17 | 46805785117332 | Fitwel Scale targeted outcome "Enhance Access to Biophilia" | n/a | API 200 |
| F18 | 17901612500628 | Scorecard weighted to 144 points | 2026-08-14 | API 200 |
| F19 | 10312977332372 | v2.1 Views of Nature (workstations only; photo rule) | 2024-10-01 | API 200 |
| F20 | 14652642140052 | Views from Dwelling Units (outdoor only) | n/a | API 200 |
| F21 | 10348153586196 | v2.1 Restorative Garden (rooftop terrace allowed) | 2026-08-06 | API 200 |
| F22 | 13749918501652 | Stormwater Management Plan (green roofs as practice) | n/a | API 200 |
| F23 | 17267275584276 | Star certification review process | 2026-10-28 | API 200 |
| F24 | 10863569863828 | Remediation process (do not quote its fee) | 2026-07-24 | API 200 |
| F25 | 12913571293716 | Exterior Maintenance Plan (landscaping, maintaining plants) | n/a | API 200 |
| F26 | https://www.fitwel.org/certification, https://www.fitwel.org/resources/fitwel-v3 | Scorecard families, v3 resources | n/a | 200 (`/standard`, `/scorecards` 404) |

Not reachable: the Fitwel digital scorecard on the Fitwel Platform (login). Fitwel calls it the authority for
requirements.

## WELL (IWBI)

HTML pages on standard.wellcertified.com returned 403 or 500 to automation. The JSON feed below is IWBI's own data and
returns 200. Cite the feed URL, or the human page `https://standard.wellcertified.com/v2/mind/nature-and-place`
(M02) only alongside the feed URL.

| ID | URL | What it supports | Access |
|---|---|---|---|
| W1 | https://v2-api.wellcertified.com/api/versions | Current version "WELL v2, Q2 2025" | 200 |
| W2 | https://resources.wellcertified.com/articles/q3-2025-addenda | Q3 2025 addenda: no feature-language changes (2025-08-13) | 200 via WebFetch; curl got a page shell |
| W3 | https://resources.wellcertified.com/articles/one-well-revision-guide | One WELL draft, M4.1 / M4.2 (2026-04-09) | 200 via WebFetch (summary only) |
| W4 | https://support.wellcertified.com/hc/en-us/articles/45165924083223-One-WELL-early-enrollment-for-residential-projects-FAQ | One WELL residential early enrollment | Search result only, not fetched |
| W5 | https://standard.wellcertified.com/mind/biophilia-ii-quantitative | WELL v1 Feature 100 (legacy) | 200 via WebFetch (summary only) |
| W6 | https://v2-api.wellcertified.com/api/features/18320 | M02 Nature and Place, precondition, M02.1 (a)/(b), M02.2 | 200 |
| W7 | https://v2-api.wellcertified.com/api/features/18320/faq | Artificial plants: allowed for M02.1(a), live required for (b)1 | 200 |
| W8 | https://v2-api.wellcertified.com/api/features/18326 | M09.1 75% / 33 ft; M09.2 5% interior area, 70% cover, 650 ft / 1.25 acre | 200 (FAQ endpoint empty) |
| W9 | https://v2-api.wellcertified.com/api/features/18324 | M07 Restorative Spaces | 200 |
| W10 | https://v2-api.wellcertified.com/api/features/18307 | V03 Aesthetic Staircases | 200 |
| W11 | https://v2-api.wellcertified.com/api/features/18308 | V05 Pedestrian-friendly streets | 200 |
| W12 | https://v2-api.wellcertified.com/api/features/18365 | N12 Gardening Space | 200 |
| W13 | https://v2-api.wellcertified.com/api/features/18358 | N07 Nutrition Education | 200 |
| W14 | https://v2-api.wellcertified.com/api/features/18382 | T09 Outdoor Thermal Comfort | 200 |
| W15 | https://v2-api.wellcertified.com/api/features/18426 | C21 Multisensory Design | 200 |
| W16 | https://v2-api.wellcertified.com/api/features/18395 | X03 soil testing | 200 |
| W17 | https://v2-api.wellcertified.com/api/features/18322 | M05 (no plants) | 200 |
| W18 | https://v2-api.wellcertified.com/api/features/18388 | S05 (no plants or living walls) | 200 |
| W19 | https://v2-api.wellcertified.com/api/features/18351 | W09 (no living walls) | 200 |
| W20 | https://v2-api.wellcertified.com/api/features/18401 | X10 Pest Management (no indoor plants); A14 checked in the same feature scan (ID not recorded) | 200 |
| W21 | https://wellcertified.com/en/articles/canada-and-well-building-standard | 2015 CaGBC and GBCI agreement on WELL in Canada | 200 via WebFetch |

Not found: `https://v2-api.wellcertified.com/api/features` (no listing endpoint, 404). The feature scan read IDs 18200
to 18460 individually.

## LEED (USGBC, GBCI, CaGBC)

usgbc.org credit library pages are rendered by JavaScript: a plain fetch returns an empty shell (no 403), a browser
renders them. Append `?return=/credits/New%20Construction/v4.1` to pin v4.1. Prefer the PDFs as citations.

| ID | URL | What it supports | Access |
|---|---|---|---|
| L1 | https://www.usgbc.org/articles/usgbc-members-approve-release-leed-v5 | v5 ratification announced 2025-04-02 | 200 (JS) |
| L2 | https://www.cagbc.org/news-resources/cagbc-news/registration-open-for-leed-v5/ | v5 registration 2025-04-28, Canada | 200 |
| L3 | https://www.cagbc.org/news-resources/cagbc-news/usgbc-opens-leed-v5-project-certification-unveils-new-tools-and-resources-for-the-worlds-most-widely-used-green-building-program/ | v5 certification opened 2025-11-03 | 200 |
| L4 | https://www.usgbc.org/sites/default/files/2026-07/LEED%20v5%20BD%2BC%20Rating%20System_July%202026.pdf (resource page https://www.usgbc.org/resources/leed-v5-rating-system-building-design-and-construction) | All v5 BD+C credit text quoted | 200 PDF |
| L5 | https://www.usgbc.org/leed/v5 | v5 for Cities status | 200 |
| L6 | https://www.usgbc.org/articles/leed-v4-and-v41-commercial-registration-close-extended-june-30-2027 | v4/v4.1 registration to 2027-06-30 | 200 (JS) |
| L7 | https://www.cagbc.org/news-resources/cagbc-news/leed-v4-4-1-registration-extension-and-updates-to-sunset-dates/ | Sunset 2033-06-30 | 200 |
| L8 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-cent-5 | v4.1 SS Heat Island Reduction | 200 (JS) |
| L9 | https://www.usgbc.org/sites/default/files/2020-05/HIR%20equation%201_0.JPG | Heat island factors 0.5 / 0.75 / 0.75 | 200 (image) |
| L10 | https://www.usgbc.org/credits/existing-buildings/v41/ss111 and https://www.usgbc.org/credits/existing-buildings/v41/ss109 | v4.1 O+M Heat Island; O+M Rainwater | 200 (JS) |
| L11 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-healthc-161 | v4.1 SS Open Space | 200 (JS) |
| L12 | https://www.usgbc.org/sites/default/files/2021-03/LEED%20v4.1%20BDC%20200110_clean.pdf | v4.1 BD+C rating system (2020-01-10): Open Space roof sentence, Habitat roof sentence, vegetated roof as LID, Places of Respite, Site Assessment, IEQ search | 200 PDF |
| L13 | https://www.usgbc.org/credits/new-construction-core-and-shell-retail-new-construction-data-centers-new-construction-4 | v4.1 Protect or Restore Habitat (15% / 25%) | 200 (JS) |
| L14 | LEED v4.1 BD+C "Getting started guide for beta participants", January 2020. Official listing: https://cagbc.org/news-resources/technical-documents/leed-v4-1-bdc-beta-guide | Vegetated roofs in Habitat; "Vegetated roofs can be counted for both credits" | Read from a PDF copy whose download URL was not recorded. Cite L12 in posts, not L14, until the copy's official URL is confirmed |
| L15 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-53 | v4.1 Rainwater Management | 200 (JS) |
| L16 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-ss104 | v4.1 Site Assessment (page not opened; content from L12) | Not opened |
| L17 | https://www.usgbc.org/credits/new-construction-schools-new-construction-retail-new-construction-data-centers-new-constru-2 | v4.1 Outdoor Water Use Reduction | 200 (JS) |
| L18 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-81 | v4.1 Quality Views | 200 (JS) |
| L19 | https://www.usgbc.org/credits/innovationcatalog/biophilicdesign (index https://www.usgbc.org/innovationcatalog) | Innovation: Designing with Nature, Biophilic Design | 200 (JS) |
| L20 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-73 | Pilot EQpc123 (closed 2022-08-12; green wall example) | 200 (JS) |
| L21 | https://www.usgbc.org/credits/new-construction-core-and-shell-schools-new-construction-retail-new-construction-data-90 | Innovation: WELL Features | 200 (JS) |
| L22 | https://www.usgbc.org/credits/SSpc158 | Pilot SSpc158 carbon sequestration through plantings | 200 (JS) |
| L23 | https://www.usgbc.org/sites/default/files/2026-07/LEED%20v5%20ID%2BC%20Rating%20System_July%202026.pdf | v5 ID+C EQc2 Integrated Biophilic Design | 200 PDF |
| L24 | https://www.usgbc.org/sites/default/files/2026-07/LEED%20v5%20O%2BM%20Rating%20System_July%202026.pdf | v5 O+M Heat Island, Occupant Experience Performance | 200 PDF |
| L25 | https://www.gbci.org/canada-green-building-council-oversee-leed-certification-canada | CaGBC oversees LEED in Canada since 2022-03-18 | 200 |
| L26 | https://www.cagbc.org/wp-content/uploads/2022/12/LEED_v4_Canadian_ACP_Language_as_of_20210108.pdf (guidance page https://www.cagbc.org/news-resources/technical-documents/canadian-alternative-compliance-path-guidance/) | Canadian ACPs | 200 PDF |
| L27 | https://www.toronto.ca/legdocs/municode/1184_492.pdf and https://www.toronto.ca/city-government/planning-development/official-plan-guidelines/green-roofs/green-roof-bylaw/ | Toronto Chapter 492 Green Roofs | 200 |
| L28 | https://www.toronto.ca/city-government/planning-development/official-plan-guidelines/toronto-green-standard/ and https://www.toronto.ca/city-government/planning-development/official-plan-guidelines/toronto-green-standard/toronto-green-standard-version-4/mid-to-high-rise-residential-non-residential-version-4/ecology-biodiversity/ | Toronto Green Standard v4, Bill 98 voluntary marking | 200 |

Blocked or missing:

| URL | Result |
|---|---|
| https://build.usgbc.org/bdc41 | 404 |
| https://usgbc.my.site.com/support/s/article/LEED-v5 | Did not render |
| https://vancouver.ca/home-property-development/green-rainwater-infrastructure-policies-and-reports.aspx | 403 (Cloudflare bot check) |
| https://vancouver.ca/green-vancouver/climate-adaptation-and-rainwater-management.aspx | 403 |
| https://council.vancouver.ca/20190723/documents/p10.pdf | 403 |
| https://vancouver.ca/home-property-development/rainwater-management.aspx | 403 (found by a second search, 2026-12-11) |
| https://council.vancouver.ca/20240611/documents/r3.pdf | 403 (council report 2024-05-10, rainwater requirements) |
| vancouver.ca rainwater bulletin and green infrastructure manual PDFs | 403 (filenames guessed, never read) |
| LEED v4.1 and v5 reference guides | Paid; not read |

Not researched: gov.bc.ca, ontario.ca.

## Third-party context (not citable for facts)

Seven Ambius documents, read from the industry store on the VM (`~/.local/share/content-engine/industry/benjis/
items.jsonl`, rows with `url` starting `ambius:drive/`). Ambius is a competitor (a Rentokil division); its material is
all rights reserved. Paraphrase only, never quote, never cite as a source in a post, and never use its statistics.

| Document | What it claims (paraphrased) | Status against official sources |
|---|---|---|
| Healthy Building Guide: Fitwel | Lists plants and green walls under Fitwel "Indoor environments" and "Workspaces"; green roofs under "Outdoor spaces"; says it "may be able to contribute" | No strategy or threshold named. Our Fitwel file has the actual criteria |
| Healthy Building Guide: LEED | Maps green walls and plants to IAQ, acoustics and innovation (biophilic design, restorative spaces, enhanced access to nature) | IAQ and acoustics: not supported by v4.1 text. Innovation biophilic credit exists (L19) |
| The WELL Building Standard guide | Maps plants and living walls to M02 (precondition), M05, M07, M09, S05, W09 | M02, M07, M09 confirmed. M05, S05, W09 refuted (W17 to W19) |
| Plants in "Green Buildings" (2008) | Plants can shade, cool, humidify, reduce dust, CO2 and noise; rating schemes favour engineered systems; credit for plants depends on assessors | Predates Fitwel and WELL v2. Performance figures not usable (brand bans health and ROI claims). The "assessor decides" point matches all three standards |
| Nature-inspired interior landscaping (2011) | Eight biophilic design elements; productivity percentages from Knight research | Design ideas only; statistics not usable |
| Enrich the office: why lean is mean (2009) | Workspace enrichment and productivity | Off topic for certification; not usable |
| Health, happiness and higher returns (2009) | Care-home design and wellbeing | Off topic |

Internal context also read: `benjis-newwebsite` worktree notes `docs/content/fitwel-well-page-review.md` and
`docs/content/fitwel-well-positioning-brief.md`, and the live post `content/blog/office-plants-well-fitwel-certification.mdx`
(do not duplicate it).
