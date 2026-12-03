// Pending PRs tab — renderPendingPrsPage (src/render.js). The page renders the last stored snapshot
// grouped by repo: one section per repo (name linked to its pulls page, PR count), then a table of its
// open PRs, oldest first (PR number + title linked, author, CI, review, age). Empty and stale states
// never throw. Expected strings are written by hand from the design, never copied from src/.

import { describe, it, expect } from 'vitest';
import { renderPendingPrsPage, PAGE_REFRESH_SECS } from '../src/render.js';

const NOW = Date.parse('2026-12-03T12:00:00Z') / 1000;

function pr(overrides = {}) {
  return {
    number: 12,
    title: 'Add pending PRs tab',
    url: 'https://github.com/jpmoya/claude-agents/pull/12',
    author: 'jpmoya',
    created_at: '2026-12-03T10:00:00Z',
    ci_status: 'passing',
    review_state: 'review_required',
    is_draft: false,
    ...overrides,
  };
}

function record(repos, overrides = {}) {
  return {
    generated_at: '2026-12-03T10:00:00Z',
    received_at: '2026-12-03T10:00:05Z',
    repos,
    ...overrides,
  };
}

/** The markup of the section for `repo`, or '' when there is none. */
function sectionFor(html, repo) {
  const sections = html.match(/<section class="group prs-repo">[\s\S]*?<\/section>/g) || [];
  return sections.find((s) => s.includes(`>${repo}</a>`)) || '';
}

/** The PR numbers in a section, in row order. */
function rowNumbers(section) {
  return [...section.matchAll(/<tr class="pr-row">[\s\S]*?>#(\d+)/g)].map((m) => Number(m[1]));
}

describe('renderPendingPrsPage — page frame', () => {
  it('is a full document with the title, the nav (Pending PRs current) and the refresh meta tag', () => {
    const html = renderPendingPrsPage(record([]), NOW);
    expect(html.startsWith('<!doctype html>')).toBe(true);
    expect(html).toContain('<h1>Pending PRs</h1>');
    expect(html).toMatch(/<nav>[\s\S]*<a href="\/prs" aria-current="page">Pending PRs<\/a>[\s\S]*<\/nav>/);
    expect(html).toContain(`<meta http-equiv="refresh" content="${PAGE_REFRESH_SECS}">`);
  });
});

describe('renderPendingPrsPage — empty states', () => {
  it('no snapshot yet: names the collector, renders no repo section', () => {
    const html = renderPendingPrsPage(null, NOW);
    expect(html).toContain(
      '<p class="empty">No pending-PR snapshot yet. The collector (skills/orchestrate/push-pending-prs.sh) fills this tab a few times a day.</p>',
    );
    expect(html).not.toContain('<section class="group prs-repo">');
  });

  it('a snapshot with no repos says so', () => {
    const html = renderPendingPrsPage(record([]), NOW);
    expect(html).toContain('<p class="empty">The last snapshot listed no repos.</p>');
    expect(html).not.toContain('<section class="group prs-repo">');
  });

  it('a repo with no open PRs keeps its section with a "No open PRs." line and no table', () => {
    const html = renderPendingPrsPage(record([{ repo: 'Benjis-Plants/benjis-sales-tool', prs: [] }]), NOW);
    const section = sectionFor(html, 'Benjis-Plants/benjis-sales-tool');
    expect(section).toContain('<p class="empty">No open PRs.</p>');
    expect(section).not.toContain('<table');
  });
});

describe('renderPendingPrsPage — summary and freshness', () => {
  it('counts PRs and repos and states the update time in CET', () => {
    const html = renderPendingPrsPage(
      record([
        { repo: 'jpmoya/claude-agents', prs: [pr(), pr({ number: 13, url: 'https://github.com/jpmoya/claude-agents/pull/13' })] },
        { repo: 'Benjis-Plants/benjis-ops-tool', prs: [pr({ number: 7, url: 'https://github.com/Benjis-Plants/benjis-ops-tool/pull/7' })] },
      ]),
      NOW,
    );
    // 10:00:05Z on 3 Dec 2026 (a Thursday) is 11:00 in Madrid (CET, UTC+1).
    expect(html).toContain('<p class="prs-summary">3 open PRs across 2 repos · updated Thu 3 Dec, 11:00 CET</p>');
  });

  it('uses the singular for one PR in one repo', () => {
    const html = renderPendingPrsPage(record([{ repo: 'jpmoya/claude-agents', prs: [pr()] }]), NOW);
    expect(html).toContain('<p class="prs-summary">1 open PR across 1 repo · updated');
  });

  it('a snapshot received under 9 h ago has no stale badge', () => {
    const html = renderPendingPrsPage(record([], { received_at: '2026-12-03T03:00:01Z' }), NOW);
    expect(html).not.toContain('badge stale');
  });

  it('a snapshot received 9 h or more ago carries a stale badge and a note', () => {
    const html = renderPendingPrsPage(record([], { received_at: '2026-12-03T03:00:00Z' }), NOW);
    expect(html).toContain('<span class="badge stale">stale</span>');
    expect(html).toContain('No update for over 9 h: the collector may be down.');
  });

  it('a record without received_at is treated as stale, never as fresh', () => {
    const html = renderPendingPrsPage(record([], { received_at: null }), NOW);
    expect(html).toContain('<span class="badge stale">stale</span>');
  });
});

describe('renderPendingPrsPage — grouped by repo', () => {
  const html = renderPendingPrsPage(
    record([
      { repo: 'jpmoya/claude-agents', prs: [pr()] },
      {
        repo: 'Benjis-Plants/benjis-ops-tool',
        prs: [
          pr({ number: 30, url: 'https://github.com/Benjis-Plants/benjis-ops-tool/pull/30', created_at: '2026-12-03T11:30:00Z' }),
          pr({ number: 10, url: 'https://github.com/Benjis-Plants/benjis-ops-tool/pull/10', created_at: '2026-11-28T12:00:00Z' }),
          pr({ number: 20, url: 'https://github.com/Benjis-Plants/benjis-ops-tool/pull/20', created_at: null }),
          pr({ number: 15, url: 'https://github.com/Benjis-Plants/benjis-ops-tool/pull/15', created_at: '2026-12-02T12:00:00Z' }),
        ],
      },
    ]),
    NOW,
  );

  it('one section per repo, in snapshot order, each headed by the repo linked to its pulls page with its count', () => {
    const headings = [...html.matchAll(/<section class="group prs-repo">\s*<h2>([\s\S]*?)<\/h2>/g)].map((m) => m[1]);
    expect(headings).toEqual([
      '<a href="https://github.com/jpmoya/claude-agents/pulls">jpmoya/claude-agents</a> <span class="count">1</span>',
      '<a href="https://github.com/Benjis-Plants/benjis-ops-tool/pulls">Benjis-Plants/benjis-ops-tool</a> <span class="count">4</span>',
    ]);
  });

  it("each PR sits only in its own repo's section", () => {
    expect(rowNumbers(sectionFor(html, 'jpmoya/claude-agents'))).toEqual([12]);
  });

  it('rows are oldest first; a PR without created_at goes last', () => {
    expect(rowNumbers(sectionFor(html, 'Benjis-Plants/benjis-ops-tool'))).toEqual([10, 15, 30, 20]);
  });

  it('has the column headers PR, Author, CI, Review, Age', () => {
    const section = sectionFor(html, 'jpmoya/claude-agents');
    const headers = [...section.matchAll(/<th>([^<]*)<\/th>/g)].map((m) => m[1]);
    expect(headers).toEqual(['PR', 'Author', 'CI', 'Review', 'Age']);
  });

  it('ages read in minutes under an hour, hours under two days, days after that', () => {
    const ops = sectionFor(html, 'Benjis-Plants/benjis-ops-tool');
    expect(ops).toContain('<td data-label="Age">30 min</td>'); // #30, 30 min
    expect(ops).toContain('<td data-label="Age">24 h</td>'); // #15, 24 h
    expect(ops).toContain('<td data-label="Age">5 d</td>'); // #10, 5 days
    expect(ops).toContain('<td data-label="Age"></td>'); // #20, no created_at
  });
});

describe('renderPendingPrsPage — a PR row', () => {
  const row = (overrides) => {
    const html = renderPendingPrsPage(record([{ repo: 'jpmoya/claude-agents', prs: [pr(overrides)] }]), NOW);
    return /<tr class="pr-row">[\s\S]*?<\/tr>/.exec(html)[0];
  };

  it('links "#number title" to the PR and shows the author', () => {
    const r = row({});
    expect(r).toContain('<a href="https://github.com/jpmoya/claude-agents/pull/12">#12 Add pending PRs tab</a>');
    expect(r).toContain('<td data-label="Author">jpmoya</td>');
  });

  it('a PR with no title links "#number" alone; no author leaves the cell empty', () => {
    const r = row({ title: null, author: null });
    expect(r).toContain('<a href="https://github.com/jpmoya/claude-agents/pull/12">#12</a>');
    expect(r).toContain('<td data-label="Author"></td>');
  });

  it('escapes the title and never emits an href for a url that is not a PR URL', () => {
    const r = row({ title: '<img src=x onerror=alert(1)> & "q"', url: 'javascript:alert(1)' });
    expect(r).toContain('#12 &lt;img src=x onerror=alert(1)&gt; &amp; &quot;q&quot;');
    expect(r).not.toContain('<img');
    expect(r).not.toContain('href="javascript');
    expect(r).not.toContain('<a href');
  });

  it('marks a draft', () => {
    expect(row({ is_draft: true })).toContain('<span class="badge nodata">draft</span>');
    expect(row({ is_draft: false })).not.toContain('>draft<');
  });

  it.each([
    ['passing', '<span class="badge live">passing</span>'],
    ['failing', '<span class="badge offline">failing</span>'],
    ['pending', '<span class="badge stale">running</span>'],
    ['none', '<span class="badge nodata">no checks</span>'],
    ['bogus', '<span class="badge nodata">no checks</span>'],
  ])('CI %s -> %s', (ci_status, badge) => {
    expect(row({ ci_status })).toContain(`<td data-label="CI">${badge}</td>`);
  });

  it.each([
    ['approved', '<span class="badge live">approved</span>'],
    ['changes_requested', '<span class="badge offline">changes requested</span>'],
    ['review_required', '<span class="badge stale">needs review</span>'],
    ['none', '<span class="muted">no review rule</span>'],
    ['bogus', '<span class="muted">no review rule</span>'],
  ])('review %s -> %s', (review_state, cell) => {
    expect(row({ review_state })).toContain(`<td data-label="Review">${cell}</td>`);
  });
});

describe('renderPendingPrsPage — age boundaries', () => {
  const ageOf = (created_at) => {
    const html = renderPendingPrsPage(record([{ repo: 'jpmoya/claude-agents', prs: [pr({ created_at })] }]), NOW);
    return /<td data-label="Age">([^<]*)<\/td>/.exec(html)[1];
  };

  it.each([
    ['2026-12-03T11:59:30Z', '0 min'],
    ['2026-12-03T11:00:01Z', '59 min'],
    ['2026-12-03T11:00:00Z', '1 h'],
    ['2026-12-01T12:00:01Z', '47 h'],
    ['2026-12-01T12:00:00Z', '2 d'],
    ['2026-12-04T12:00:00Z', '0 min'], // a clock skew into the future never reads negative
  ])('created %s -> %s', (created_at, expected) => {
    expect(ageOf(created_at)).toBe(expected);
  });
});
