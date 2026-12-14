// Staying signed in on a trusted phone.
//
// The console's normal limits (lib/session-limits.ts) suit a shared laptop:
// sign out after 30 idle minutes and sign in again every 12 hours. An admin who
// installs the console on their phone and turns on "Stay signed in" with their
// fingerprint or face (a passkey kept on that phone) gets a lock instead:
//
//   * 30 idle minutes, or 12 hours since the last unlock, LOCK the console.
//     Unlocking takes the fingerprint or face that the passkey asks for, and
//     the server checks that the passkey's signature matches the one this phone
//     enrolled. Nothing reaches a console page while it is locked.
//   * A full sign-in (password or Google) is needed again 30 days after the
//     last one.
//
// That is never weaker than the normal limits. Someone holding the phone
// cannot get past the lock without the owner's fingerprint, and someone who
// copies the cookies gets at most what they get today: the unlock lasts
// 30 idle minutes and never more than 12 hours.
//
// Pure: no server or browser imports, so node --test checks it directly.

// The normal limits, repeated here so this module imports nothing (Node's test
// runner loads it as it is). device-trust-policy.test.mjs checks they agree
// with lib/session-limits.ts.
const ABSOLUTE_LIMIT_MS = 12 * 60 * 60 * 1000;
const IDLE_LIMIT_MS = 30 * 60 * 1000;

/** A full sign-in is asked for again this long after the last one. */
export const TRUSTED_SIGN_IN_LIMIT_MS = 30 * 24 * 60 * 60 * 1000;
/** An unlock lasts this long however busy the admin is. */
export const UNLOCK_MAX_MS = ABSOLUTE_LIMIT_MS;
/** ...and this long without activity. */
export const UNLOCK_IDLE_MS = IDLE_LIMIT_MS;
/** The unlock's activity time is renewed at most this often. */
export const UNLOCK_TOUCH_EVERY_MS = 60 * 1000;

/** Signed into the httpOnly h24_device cookie when a phone is trusted. */
export type DeviceClaim = {
  v: 1;
  /** Supabase auth user id of the admin who trusted the phone. */
  s: string;
  /** Passkey credential id (base64url). */
  c: string;
  /** Passkey public key, COSE (base64url). */
  k: string;
  /** When the phone was trusted (ms). */
  t: number;
};

/** Signed into the httpOnly h24_unlock cookie while the console is open. */
export type UnlockClaim = {
  v: 1;
  s: string;
  /** Which passkey unlocked it. */
  c: string;
  /** When it was unlocked (ms): the 12-hour cap counts from here. */
  u: number;
  /** Last activity (ms): the 30-minute idle limit counts from here. */
  a: number;
};

export type SessionVerdict =
  /** Not a trusted phone for this admin: the normal limits apply. */
  | { trusted: false; expired: boolean }
  /** Trusted, and the 30-day sign-in has run out: sign in again. */
  | { trusted: true; expired: true }
  /** Trusted and locked: unlock with the passkey. */
  | { trusted: true; expired: false; locked: true }
  /** Trusted and open. `renew` is the unlock to write back, when it changed. */
  | { trusted: true; expired: false; locked: false; renew: UnlockClaim | null };

/**
 * The one decision middleware makes on every console page.
 *
 * `signedIn` is when the admin last signed in with a password or Google (from
 * the Supabase token, lib/session-limits.ts signedInAt). A sign-in in the last
 * 30 minutes that is newer than the last unlock counts as an unlock, so nobody
 * is asked for their fingerprint straight after typing their password.
 */
export function decideSession(input: {
  userId: string;
  signedIn: number | null;
  device: DeviceClaim | null;
  unlock: UnlockClaim | null;
  now?: number;
}): SessionVerdict {
  const now = input.now ?? Date.now();
  const { userId, signedIn, device } = input;

  if (!device || device.s !== userId) {
    return { trusted: false, expired: signedIn != null && now - signedIn > ABSOLUTE_LIMIT_MS };
  }
  if (signedIn != null && now - signedIn > TRUSTED_SIGN_IN_LIMIT_MS) {
    return { trusted: true, expired: true };
  }

  const unlock = input.unlock && input.unlock.s === userId && input.unlock.c === device.c ? input.unlock : null;
  if (unlock && now - unlock.u <= UNLOCK_MAX_MS && now - unlock.a <= UNLOCK_IDLE_MS && unlock.u <= now + 60_000) {
    const renew = now - unlock.a >= UNLOCK_TOUCH_EVERY_MS ? { ...unlock, a: now } : null;
    return { trusted: true, expired: false, locked: false, renew };
  }

  const freshSignIn = signedIn != null && now - signedIn <= UNLOCK_IDLE_MS && signedIn <= now + 60_000 && (!unlock || signedIn > unlock.u);
  if (freshSignIn) {
    return { trusted: true, expired: false, locked: false, renew: { v: 1, s: userId, c: device.c, u: signedIn, a: now } };
  }
  return { trusted: true, expired: false, locked: true };
}

/** Where /unlock sends the admin afterwards: a console path, never elsewhere. */
export function safeNext(next: string | null | undefined): string {
  if (!next || !next.startsWith("/dashboard") || next.startsWith("//")) return "/dashboard";
  return next;
}
