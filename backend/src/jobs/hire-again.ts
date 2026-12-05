/**
 * Hire again: a customer sends a new job straight to a provider they have
 * already finished a paid job with. Rules shared by the jobs and payment code.
 *
 * THE SHAPE (no new table, no migration):
 *
 * - The request is an ordinary `request` post, created by the backend already
 *   `assigned` to the provider. Assigned posts are in no feed, on the app, the
 *   website or the console, so a request meant for one person is never
 *   offered to anyone else.
 * - It carries `attributes._hire_again` (reserved keys start with `_`, like
 *   `_when`; the app's attribute display ignores keys it has no schema for).
 * - The provider says yes by having an APPLICATION on it, written by the
 *   accept endpoint. Every other job already has one from the provider before
 *   they can be selected, so "the selected provider has applied" is the one
 *   rule that makes a job payable, on both paths.
 * - A decline or a withdrawal cancels the post AND clears
 *   selected_provider_id. A cancelled post with a provider on it counts as a
 *   concluded job in fn_recompute_provider_reputation, so leaving the provider
 *   on it would lower the completion rate of someone who only said no.
 *
 * WHAT THE MARKER IS NOT: a security boundary. The author can edit their own
 * post's attributes (posts_update_owner), so stripping the marker would let a
 * customer pay before the provider said yes. That only hurts the customer
 * (their money is held; the provider can still be refunded through a
 * dispute). Nothing here trusts the marker to protect anyone else.
 */
export const HIRE_AGAIN_KEY = '_hire_again';

export type HireAgainClosed = 'declined' | 'withdrawn';
export type HireAgainState = 'awaiting_provider' | 'accepted' | HireAgainClosed;

export interface HireAgainMarker {
  provider_id: string;
  /** The earlier job this one was copied from (title, place, last price). */
  from_post_id: string;
  asked_at: string;
  closed?: HireAgainClosed;
  closed_at?: string;
}

export function readHireAgainMarker(attributes: unknown): HireAgainMarker | null {
  if (!attributes || typeof attributes !== 'object') return null;
  const raw = (attributes as Record<string, unknown>)[HIRE_AGAIN_KEY];
  if (!raw || typeof raw !== 'object') return null;
  const m = raw as Record<string, unknown>;
  if (typeof m.provider_id !== 'string' || m.provider_id === '') return null;
  if (typeof m.from_post_id !== 'string' || m.from_post_id === '') return null;
  const closed = m.closed === 'declined' || m.closed === 'withdrawn' ? m.closed : undefined;
  return {
    provider_id: m.provider_id,
    from_post_id: m.from_post_id,
    asked_at: typeof m.asked_at === 'string' ? m.asked_at : '',
    ...(closed ? { closed, closed_at: typeof m.closed_at === 'string' ? m.closed_at : '' } : {}),
  };
}

export function hireAgainState(i: { marker: HireAgainMarker; providerAccepted: boolean }): HireAgainState {
  if (i.marker.closed) return i.marker.closed;
  return i.providerAccepted ? 'accepted' : 'awaiting_provider';
}

/** Payment waits while this is true. */
export function hireAgainAwaitingProvider(i: { marker: HireAgainMarker; providerAccepted: boolean }): boolean {
  return hireAgainState(i) === 'awaiting_provider';
}

/** Limits on what the customer can type into the request. */
export const HIRE_AGAIN_LIMITS = {
  minPrice: 100, // the smallest job Help24 takes payment for (fee.ts)
  maxPrice: 1_000_000,
  titleMin: 3,
  titleMax: 120,
  descriptionMax: 2_000,
} as const;

/** Longest private label for a provider, in characters (migration 149 checks the same). */
export const PROVIDER_LABEL_MAX = 60;

export const HIRE_AGAIN_URGENCIES = ['urgent', 'soon', 'flexible'] as const;
export type HireAgainUrgency = (typeof HIRE_AGAIN_URGENCIES)[number];
