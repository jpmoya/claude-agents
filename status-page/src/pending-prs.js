// src/pending-prs.js — the Pending PRs tab's storage contract. One KV key, written only by
// POST /prs/push (skills/orchestrate/push-pending-prs.sh, run from the supervisor tick on one host a
// few times a day). Each push replaces the key wholesale, never merges: a PR merged or closed since the
// last run simply is not in the next snapshot. GET /prs renders whatever was stored last.
//
// Stored value: the snapshot validated by validatePendingPrsSnapshot (src/validate.js) plus the
// Worker's own `received_at`, which drives the stale note (the collector's cadence is 3 h, so three
// missed runs read as stale).

import { validatePendingPrsSnapshot } from "./validate.js";

export const PENDING_PRS_KV_KEY = "prs:pending:items";
export const MAX_PENDING_PRS_PUSH_BYTES = 256 * 1024;
export const PENDING_PRS_STALE_SECS = 9 * 3600;

/**
 * Reads the stored record. Missing, unparseable or no-longer-valid values read as null (the page's
 * empty state), never a throw: the stored value is re-validated, so a bad write can't break the page.
 * @param {string | null} raw
 * @returns {({generated_at: string, repos: object[], received_at: string | null}) | null}
 */
export function loadPendingPrsRecord(raw) {
  if (typeof raw !== "string" || raw === "") return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  const result = validatePendingPrsSnapshot(parsed);
  if (!result.ok) return null;
  const received_at =
    typeof parsed.received_at === "string" ? parsed.received_at : null;
  return { ...result.value, received_at };
}
