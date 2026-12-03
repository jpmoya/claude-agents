// Pending PRs tab — validatePendingPrsSnapshot (src/validate.js). The push from
// skills/orchestrate/push-pending-prs.sh is rebuilt from an allowlist before it reaches KV: a bad
// top-level shape is rejected (400 at the route), a bad repo or PR entry is dropped, an unknown enum
// value falls back to a fixed one, and unknown keys never survive. Every "bad" case is paired with a
// valid control so a validator that ignores the field fails it. Expected values are hand-written.

import { describe, it, expect } from 'vitest';
import { validatePendingPrsSnapshot } from '../src/validate.js';

function pr(overrides = {}) {
  return {
    number: 12,
    title: 'Add pending PRs tab',
    url: 'https://github.com/jpmoya/claude-agents/pull/12',
    author: 'jpmoya',
    created_at: '2026-12-01T09:00:00Z',
    ci_status: 'passing',
    review_state: 'review_required',
    is_draft: false,
    ...overrides,
  };
}

function snapshot(repos, overrides = {}) {
  return { generated_at: '2026-12-03T10:00:00Z', repos, ...overrides };
}

function reposOf(repos) {
  const result = validatePendingPrsSnapshot(snapshot(repos));
  expect(result.ok).toBe(true);
  return result.value.repos;
}

function prsOf(prs, repo = 'jpmoya/claude-agents') {
  const repos = reposOf([{ repo, prs }]);
  expect(repos).toHaveLength(1);
  return repos[0].prs;
}

describe('validatePendingPrsSnapshot — top-level shape', () => {
  it('a valid snapshot survives unchanged', () => {
    const body = snapshot([{ repo: 'jpmoya/claude-agents', prs: [pr()] }]);
    expect(validatePendingPrsSnapshot(body)).toEqual({ ok: true, value: body });
  });

  it('an empty repo list is valid (nothing to review is a real state)', () => {
    expect(validatePendingPrsSnapshot(snapshot([]))).toEqual({
      ok: true,
      value: { generated_at: '2026-12-03T10:00:00Z', repos: [] },
    });
  });

  it.each([
    ['null', null],
    ['an array', []],
    ['a string', 'nope'],
  ])('rejects a body that is %s', (_label, body) => {
    expect(validatePendingPrsSnapshot(body)).toEqual({ ok: false, reason: 'bad-shape' });
  });

  it.each([
    ['missing', undefined],
    ['not ISO', '3 Dec 2026'],
    ['without Z', '2026-12-03T10:00:00'],
    ['a number', 1733220000],
  ])('rejects a generated_at that is %s', (_label, generated_at) => {
    const body = snapshot([], { generated_at });
    expect(validatePendingPrsSnapshot(body)).toEqual({ ok: false, reason: 'bad-shape' });
  });

  it.each([
    ['missing', undefined],
    ['an object', { repo: 'a/b', prs: [] }],
    ['a string', 'a/b'],
  ])('rejects a repos field that is %s', (_label, repos) => {
    expect(validatePendingPrsSnapshot(snapshot(repos))).toEqual({ ok: false, reason: 'bad-shape' });
  });

  it('rejects more than 30 repos', () => {
    const repos = Array.from({ length: 31 }, (_, i) => ({ repo: `o/r${i}`, prs: [] }));
    expect(validatePendingPrsSnapshot(snapshot(repos))).toEqual({ ok: false, reason: 'too-many-repos' });
    expect(validatePendingPrsSnapshot(snapshot(repos.slice(0, 30))).ok).toBe(true);
  });

  it('drops unknown top-level keys', () => {
    const result = validatePendingPrsSnapshot(snapshot([], { token: 'ghp_secret', extra: 1 }));
    expect(result.value).toEqual({ generated_at: '2026-12-03T10:00:00Z', repos: [] });
  });
});

describe('validatePendingPrsSnapshot — repo entries', () => {
  it('drops a repo entry whose name is not owner/name, keeps the valid one', () => {
    const repos = reposOf([
      { repo: 'not a repo', prs: [] },
      { repo: 'owner/name/extra', prs: [] },
      { repo: '<b>x</b>/y', prs: [] },
      { repo: 'jpmoya/claude-agents', prs: [] },
    ]);
    expect(repos).toEqual([{ repo: 'jpmoya/claude-agents', prs: [] }]);
  });

  it('drops a repo entry that is not an object or has no prs array', () => {
    const repos = reposOf([null, 'a/b', { repo: 'a/b' }, { repo: 'a/c', prs: 'x' }, { repo: 'a/d', prs: [] }]);
    expect(repos).toEqual([{ repo: 'a/d', prs: [] }]);
  });

  it('keeps the first of two entries for the same repo (case-insensitive)', () => {
    const repos = reposOf([
      { repo: 'jpmoya/claude-agents', prs: [pr()] },
      { repo: 'JPMoya/Claude-Agents', prs: [] },
    ]);
    expect(repos).toEqual([{ repo: 'jpmoya/claude-agents', prs: [pr()] }]);
  });

  it('keeps the first 100 PRs of a repo and drops the rest', () => {
    const prs = Array.from({ length: 105 }, (_, i) =>
      pr({ number: i + 1, url: `https://github.com/jpmoya/claude-agents/pull/${i + 1}` }),
    );
    const out = prsOf(prs);
    expect(out).toHaveLength(100);
    expect(out[0].number).toBe(1);
    expect(out[99].number).toBe(100);
  });
});

describe('validatePendingPrsSnapshot — PR entries', () => {
  it('drops a PR whose number is not a positive integer', () => {
    const out = prsOf([pr({ number: 0 }), pr({ number: -3 }), pr({ number: 1.5 }), pr({ number: '12' }), pr()]);
    expect(out).toEqual([pr()]);
  });

  it('drops a PR whose url is not a github.com PR URL', () => {
    const out = prsOf([
      pr({ url: 'https://evil.example/jpmoya/claude-agents/pull/12' }),
      pr({ url: 'javascript:alert(1)' }),
      pr({ url: 'https://github.com/jpmoya/claude-agents/issues/12' }),
      pr(),
    ]);
    expect(out).toEqual([pr()]);
  });

  it('drops a PR whose url names another repo or another number', () => {
    const out = prsOf([
      pr({ url: 'https://github.com/someone/else/pull/12' }),
      pr({ url: 'https://github.com/jpmoya/claude-agents/pull/13' }),
      pr(),
    ]);
    expect(out).toEqual([pr()]);
  });

  it('accepts a url whose repo differs from the group only in case', () => {
    const out = prsOf([pr({ url: 'https://github.com/JPMoya/Claude-Agents/pull/12' })]);
    expect(out).toHaveLength(1);
  });

  it('keeps the first of two PRs with the same number', () => {
    const out = prsOf([pr(), pr({ title: 'second copy' })]);
    expect(out).toEqual([pr()]);
  });

  it('collapses whitespace and control characters in the title and caps it at 140 code points', () => {
    const out = prsOf([pr({ title: '  Fix\n\tthe\u0000 thing  ' }), pr({ number: 13, url: 'https://github.com/jpmoya/claude-agents/pull/13', title: 'x'.repeat(200) })]);
    expect(out[0].title).toBe('Fix the thing');
    expect(out[1].title).toBe('x'.repeat(140));
  });

  it('a missing, blank or non-string title becomes null and the PR is kept', () => {
    const out = prsOf([pr({ title: '   ' }), pr({ number: 13, url: 'https://github.com/jpmoya/claude-agents/pull/13', title: 42 })]);
    expect(out.map((p) => p.title)).toEqual([null, null]);
  });

  it.each([
    ['jpmoya', 'jpmoya'],
    ['a-b-c', 'a-b-c'],
    ['app/dependabot', 'app/dependabot'],
    ['github-actions[bot]', 'github-actions[bot]'],
    ['<script>', null],
    ['has space', null],
    ['-leadingdash', null],
    ['x'.repeat(40), null],
    [undefined, null],
    [7, null],
  ])('author %j -> %j', (author, expected) => {
    expect(prsOf([pr({ author })])[0].author).toBe(expected);
  });

  it('a created_at that is not ISO-8601 Z becomes null', () => {
    expect(prsOf([pr({ created_at: 'yesterday' })])[0].created_at).toBe(null);
    expect(prsOf([pr()])[0].created_at).toBe('2026-12-01T09:00:00Z');
  });

  it.each(['passing', 'failing', 'pending', 'none'])('ci_status %s is kept', (ci_status) => {
    expect(prsOf([pr({ ci_status })])[0].ci_status).toBe(ci_status);
  });

  it.each([['SUCCESS'], ['green'], [undefined], [null]])('an unknown ci_status %j becomes none', (ci_status) => {
    expect(prsOf([pr({ ci_status })])[0].ci_status).toBe('none');
  });

  it.each(['approved', 'changes_requested', 'review_required', 'none'])('review_state %s is kept', (review_state) => {
    expect(prsOf([pr({ review_state })])[0].review_state).toBe(review_state);
  });

  it.each([['APPROVED'], ['lgtm'], [undefined]])('an unknown review_state %j becomes none', (review_state) => {
    expect(prsOf([pr({ review_state })])[0].review_state).toBe('none');
  });

  it('is_draft is true only for the boolean true', () => {
    expect(prsOf([pr({ is_draft: true })])[0].is_draft).toBe(true);
    expect(prsOf([pr({ is_draft: 'true' })])[0].is_draft).toBe(false);
    expect(prsOf([pr({ is_draft: undefined })])[0].is_draft).toBe(false);
  });

  it('drops unknown PR keys, including raw check output that must never be stored', () => {
    const out = prsOf([pr({ statusCheckRollup: [{ name: 'secret-job' }], body: 'long text', extra: 1 })]);
    expect(out).toEqual([pr()]);
    expect(JSON.stringify(out)).not.toContain('secret-job');
  });

  it('never spreads the input: a __proto__ key does not leak onto the PR', () => {
    const raw = JSON.parse(
      '{"generated_at":"2026-12-03T10:00:00Z","repos":[{"repo":"a/b","prs":[{"number":1,"url":"https://github.com/a/b/pull/1","__proto__":{"polluted":true}}]}]}',
    );
    const out = validatePendingPrsSnapshot(raw).value.repos[0].prs[0];
    expect(out.polluted).toBe(undefined);
    expect(Object.keys(out).sort()).toEqual(
      ['author', 'ci_status', 'created_at', 'is_draft', 'number', 'review_state', 'title', 'url'].sort(),
    );
  });
});
