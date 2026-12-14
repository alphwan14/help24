// Signed cookies for a trusted phone (lib/device-trust-policy.ts).
//
// Web Crypto only, so middleware (Edge) and route handlers (Node) share it.
// Never import this into a client component: the signing key is server-only.
//
// The key is ADMIN_DEVICE_SECRET when it is set, otherwise derived from
// SUPABASE_SERVICE_ROLE_KEY under a fixed label. Either way it never leaves the
// server. Rotating the service key (or setting ADMIN_DEVICE_SECRET) simply
// voids every trusted phone, and their admins sign in once more.

import type { DeviceClaim, UnlockClaim } from "./device-trust-policy";

export const DEVICE_COOKIE = "h24_device";
export const UNLOCK_COOKIE = "h24_unlock";
/** The passkey ceremony in progress (challenge), five minutes. */
export const CEREMONY_COOKIE = "h24_passkey";

/** The trust lasts as long as browsers keep a cookie; the 30-day sign-in limit is the real bound. */
export const DEVICE_COOKIE_MAX_AGE = 400 * 24 * 60 * 60;
export const UNLOCK_COOKIE_MAX_AGE = 12 * 60 * 60;
export const CEREMONY_MAX_AGE = 5 * 60;

export type CeremonyClaim = {
  v: 1;
  kind: "register" | "unlock";
  s: string;
  /** The challenge the passkey must sign (base64url). */
  ch: string;
  /** Issued at (ms). */
  t: number;
};

export function cookieOptions(maxAge: number) {
  return {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax" as const,
    path: "/",
    maxAge,
  };
}

const LABEL = "help24-admin-device-v1";
let keyPromise: Promise<CryptoKey | null> | null = null;

function signingKey(): Promise<CryptoKey | null> {
  keyPromise ??= (async () => {
    const enc = new TextEncoder();
    const own = process.env.ADMIN_DEVICE_SECRET;
    let material: ArrayBuffer | Uint8Array<ArrayBuffer>;
    if (own && own.length >= 32) {
      material = enc.encode(own);
    } else {
      const base = process.env.SUPABASE_SERVICE_ROLE_KEY;
      if (!base) return null;
      const baseKey = await crypto.subtle.importKey("raw", enc.encode(base), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
      material = await crypto.subtle.sign("HMAC", baseKey, enc.encode(LABEL));
    }
    return crypto.subtle.importKey("raw", material, { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
  })();
  return keyPromise;
}

/** True when this deployment can sign trusted-phone cookies at all. */
export async function deviceTrustAvailable(): Promise<boolean> {
  return (await signingKey()) != null;
}

export function toBase64Url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromBase64Url(text: string): Uint8Array<ArrayBuffer> {
  const b64 = text.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(text.length / 4) * 4, "=");
  const raw = atob(b64);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

/** `<payload>.<signature>`, both base64url. The purpose is signed in too, so
 *  one kind of cookie can never be passed off as another. */
export async function signClaim(purpose: string, claim: object): Promise<string | null> {
  const key = await signingKey();
  if (!key) return null;
  const payload = toBase64Url(new TextEncoder().encode(JSON.stringify(claim)));
  const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${purpose}.${payload}`));
  return `${payload}.${toBase64Url(new Uint8Array(sig))}`;
}

export async function verifyClaim<T>(purpose: string, token: string | null | undefined): Promise<T | null> {
  if (!token || token.length > 4096) return null;
  const dot = token.indexOf(".");
  if (dot <= 0) return null;
  const key = await signingKey();
  if (!key) return null;
  try {
    const payload = token.slice(0, dot);
    const ok = await crypto.subtle.verify(
      "HMAC",
      key,
      fromBase64Url(token.slice(dot + 1)),
      new TextEncoder().encode(`${purpose}.${payload}`),
    );
    if (!ok) return null;
    const claim = JSON.parse(new TextDecoder().decode(fromBase64Url(payload))) as { v?: unknown };
    return claim && claim.v === 1 ? (claim as T) : null;
  } catch {
    return null;
  }
}

export const readDevice = (token: string | undefined) => verifyClaim<DeviceClaim>(DEVICE_COOKIE, token);
export const readUnlock = (token: string | undefined) => verifyClaim<UnlockClaim>(UNLOCK_COOKIE, token);
export const readCeremony = (token: string | undefined) => verifyClaim<CeremonyClaim>(CEREMONY_COOKIE, token);
export const writeDevice = (claim: DeviceClaim) => signClaim(DEVICE_COOKIE, claim);
export const writeUnlock = (claim: UnlockClaim) => signClaim(UNLOCK_COOKIE, claim);
export const writeCeremony = (claim: CeremonyClaim) => signClaim(CEREMONY_COOKIE, claim);
