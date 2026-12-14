import { NextResponse } from "next/server";
import { cookies } from "next/headers";
import {
  generateAuthenticationOptions,
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse,
  type AuthenticationResponseJSON,
  type RegistrationResponseJSON,
} from "@simplewebauthn/server";
import { getSessionUser } from "@/lib/supabase-server";
import { resolveAdminAccess } from "@/lib/admin-identity";
import { isPartnerHost } from "@/lib/partners/hosts";
import { recordSecurityEvent } from "@/lib/security-log";
import { ADMIN_TOKEN_COOKIE } from "@/lib/api";
import { greetingName } from "@/lib/greeting-cookie";
import { renewArbitration } from "@/lib/arbitration-session";
import {
  CEREMONY_COOKIE,
  CEREMONY_MAX_AGE,
  DEVICE_COOKIE,
  DEVICE_COOKIE_MAX_AGE,
  UNLOCK_COOKIE,
  UNLOCK_COOKIE_MAX_AGE,
  cookieOptions,
  fromBase64Url,
  readCeremony,
  readDevice,
  readUnlock,
  toBase64Url,
  writeCeremony,
  writeDevice,
  writeUnlock,
} from "@/lib/device-trust";
import { UNLOCK_IDLE_MS, UNLOCK_MAX_MS, UNLOCK_TOUCH_EVERY_MS } from "@/lib/device-trust-policy";

export const dynamic = "force-dynamic";

/**
 * /api/device/<action>: trusting this phone with a passkey and unlocking it
 * (lib/device-trust-policy.ts).
 *
 *   POST register-options  passkey options for "Stay signed in on this phone"
 *   POST register          check the new passkey, trust the phone, open it
 *   POST unlock-options    passkey options for the lock screen
 *   POST unlock            check the fingerprint/face signature, open the console
 *   POST touch             the admin is active: renew the 30-minute window
 *   POST lock              lock now (the idle limit, on a trusted phone)
 *   POST forget            stop trusting this phone
 *
 * Every action needs a signed-in Supabase session. Trusting a phone also needs
 * the admin gate (lib/admin-identity.ts); unlocking needs this phone's own
 * trusted passkey for the same person. The passkey itself is checked here, on
 * the server, against the public key signed into this phone's h24_device
 * cookie, so a cookie cannot be made up and a signature cannot be replayed (the
 * challenge is single use and lives five minutes).
 *
 * POST only: a cross-site page cannot send these with the cookies attached
 * (SameSite=Lax), and none of them reveals anything.
 */
export async function POST(request: Request, { params }: { params: Promise<{ action: string }> }) {
  const { action } = await params;
  if (isPartnerHost(request.headers.get("host"))) return notFound();

  switch (action) {
    case "register-options":
      return registerOptions(request);
    case "register":
      return register(request);
    case "unlock-options":
      return unlockOptions(request);
    case "unlock":
      return unlock(request);
    case "touch":
      return touch();
    case "lock":
      return lock();
    case "forget":
      return forget();
    default:
      return notFound();
  }
}

function notFound() {
  return NextResponse.json({ ok: false }, { status: 404 });
}

function refused(status: number, reason: string) {
  return NextResponse.json({ ok: false, reason }, { status });
}

/** The site the passkey belongs to: this host, as the browser sees it. */
function relyingParty(request: Request): { rpID: string; origin: string } | null {
  const host = request.headers.get("x-forwarded-host") ?? request.headers.get("host");
  if (!host) return null;
  const rpID = host.split(":")[0].toLowerCase();
  const local = rpID === "localhost" || rpID === "127.0.0.1";
  const proto = request.headers.get("x-forwarded-proto") ?? (local ? "http" : "https");
  return { rpID, origin: `${proto}://${host}` };
}

async function body<T>(request: Request): Promise<T | null> {
  try {
    return (await request.json()) as T;
  } catch {
    return null;
  }
}

async function registerOptions(request: Request) {
  const user = await getSessionUser();
  if (!user) return refused(401, "no-session");
  const access = await resolveAdminAccess(user.id);
  if (!access.ok) return refused(403, access.reason);
  const rp = relyingParty(request);
  if (!rp) return refused(400, "no-host");

  const store = await cookies();
  const existing = await readDevice(store.get(DEVICE_COOKIE)?.value);
  const name = (await greetingName()) ?? user.email ?? "Admin";
  const options = await generateRegistrationOptions({
    rpName: "Help24 Admin",
    rpID: rp.rpID,
    userName: user.email ?? user.id,
    userDisplayName: name,
    userID: new TextEncoder().encode(user.id),
    attestationType: "none",
    authenticatorSelection: {
      authenticatorAttachment: "platform",
      residentKey: "discouraged",
      userVerification: "required",
    },
    excludeCredentials: existing && existing.s === user.id ? [{ id: existing.c }] : [],
    timeout: 60_000,
  });

  const ceremony = await writeCeremony({ v: 1, kind: "register", s: user.id, ch: options.challenge, t: Date.now() });
  if (!ceremony) return refused(503, "not-configured");
  store.set(CEREMONY_COOKIE, ceremony, cookieOptions(CEREMONY_MAX_AGE));
  return NextResponse.json({ ok: true, options });
}

async function register(request: Request) {
  const user = await getSessionUser();
  if (!user) return refused(401, "no-session");
  const access = await resolveAdminAccess(user.id);
  if (!access.ok) return refused(403, access.reason);
  const rp = relyingParty(request);
  if (!rp) return refused(400, "no-host");

  const store = await cookies();
  const ceremony = await readCeremony(store.get(CEREMONY_COOKIE)?.value);
  store.delete(CEREMONY_COOKIE);
  if (!ceremony || ceremony.kind !== "register" || ceremony.s !== user.id || Date.now() - ceremony.t > CEREMONY_MAX_AGE * 1000) {
    return refused(400, "expired");
  }
  const response = await body<RegistrationResponseJSON>(request);
  if (!response) return refused(400, "bad-request");

  try {
    const result = await verifyRegistrationResponse({
      response,
      expectedChallenge: ceremony.ch,
      expectedOrigin: rp.origin,
      expectedRPID: rp.rpID,
      requireUserVerification: true,
    });
    if (!result.verified) return refused(400, "not-verified");
    const { credential } = result.registrationInfo;
    const now = Date.now();
    const device = await writeDevice({ v: 1, s: user.id, c: credential.id, k: toBase64Url(credential.publicKey), t: now });
    const unlocked = await writeUnlock({ v: 1, s: user.id, c: credential.id, u: now, a: now });
    if (!device || !unlocked) return refused(503, "not-configured");
    store.set(DEVICE_COOKIE, device, cookieOptions(DEVICE_COOKIE_MAX_AGE));
    store.set(UNLOCK_COOKIE, unlocked, cookieOptions(UNLOCK_COOKIE_MAX_AGE));
    await recordSecurityEvent(
      { event: "device.trusted", outcome: "success", actorKind: "admin", email: user.email, detail: { backed_up: result.registrationInfo.credentialBackedUp } },
      request.headers,
    );
    return NextResponse.json({ ok: true });
  } catch (e) {
    console.log(`[Device] passkey registration refused: ${(e as Error).message}`);
    return refused(400, "not-verified");
  }
}

async function unlockOptions(request: Request) {
  const user = await getSessionUser();
  if (!user) return refused(401, "no-session");
  const rp = relyingParty(request);
  if (!rp) return refused(400, "no-host");
  const store = await cookies();
  const device = await readDevice(store.get(DEVICE_COOKIE)?.value);
  if (!device || device.s !== user.id) return refused(403, "not-trusted");

  const options = await generateAuthenticationOptions({
    rpID: rp.rpID,
    allowCredentials: [{ id: device.c, transports: ["internal", "hybrid"] }],
    userVerification: "required",
    timeout: 60_000,
  });
  const ceremony = await writeCeremony({ v: 1, kind: "unlock", s: user.id, ch: options.challenge, t: Date.now() });
  if (!ceremony) return refused(503, "not-configured");
  store.set(CEREMONY_COOKIE, ceremony, cookieOptions(CEREMONY_MAX_AGE));
  return NextResponse.json({ ok: true, options });
}

async function unlock(request: Request) {
  const user = await getSessionUser();
  if (!user) return refused(401, "no-session");
  const rp = relyingParty(request);
  if (!rp) return refused(400, "no-host");
  const store = await cookies();
  const device = await readDevice(store.get(DEVICE_COOKIE)?.value);
  if (!device || device.s !== user.id) return refused(403, "not-trusted");
  const ceremony = await readCeremony(store.get(CEREMONY_COOKIE)?.value);
  store.delete(CEREMONY_COOKIE);
  if (!ceremony || ceremony.kind !== "unlock" || ceremony.s !== user.id || Date.now() - ceremony.t > CEREMONY_MAX_AGE * 1000) {
    return refused(400, "expired");
  }
  const response = await body<AuthenticationResponseJSON>(request);
  if (!response || response.id !== device.c) return refused(400, "bad-request");

  try {
    const result = await verifyAuthenticationResponse({
      response,
      expectedChallenge: ceremony.ch,
      expectedOrigin: rp.origin,
      expectedRPID: rp.rpID,
      credential: { id: device.c, publicKey: fromBase64Url(device.k), counter: 0 },
      requireUserVerification: true,
    });
    if (!result.verified) throw new Error("not verified");
  } catch (e) {
    console.log(`[Device] unlock refused: ${(e as Error).message}`);
    await recordSecurityEvent({ event: "unlock.failed", outcome: "failure", actorKind: "admin", email: user.email }, request.headers);
    return refused(401, "not-verified");
  }

  const now = Date.now();
  const unlocked = await writeUnlock({ v: 1, s: user.id, c: device.c, u: now, a: now });
  if (!unlocked) return refused(503, "not-configured");
  store.set(UNLOCK_COOKIE, unlocked, cookieOptions(UNLOCK_COOKIE_MAX_AGE));
  // The admin key went when the console locked. Mint it again here, so the
  // console opens ready instead of behind "Opening the console". Best effort:
  // the shell restores it the usual way if this fails.
  await Promise.all([
    renewArbitration(),
    recordSecurityEvent({ event: "console.unlocked", outcome: "success", actorKind: "admin", email: user.email }, request.headers),
  ]);
  return NextResponse.json({ ok: true });
}

/** Activity the server cannot see (reading, scrolling) keeps the unlock open. */
async function touch() {
  const store = await cookies();
  const unlock = await readUnlock(store.get(UNLOCK_COOKIE)?.value);
  const now = Date.now();
  if (!unlock || now - unlock.u > UNLOCK_MAX_MS || now - unlock.a > UNLOCK_IDLE_MS) return refused(401, "locked");
  if (now - unlock.a >= UNLOCK_TOUCH_EVERY_MS) {
    const renewed = await writeUnlock({ ...unlock, a: now });
    if (renewed) store.set(UNLOCK_COOKIE, renewed, cookieOptions(UNLOCK_COOKIE_MAX_AGE));
  }
  return NextResponse.json({ ok: true });
}

/** Lock: the unlock and the console's admin key go; the sign-in and the passkey stay. */
async function lock() {
  const store = await cookies();
  store.delete(UNLOCK_COOKIE);
  store.delete(ADMIN_TOKEN_COOKIE);
  return new NextResponse(null, { status: 204 });
}

/** Stop trusting this phone ("Sign in with password instead", or a passkey that is gone). */
async function forget() {
  const store = await cookies();
  store.delete(DEVICE_COOKIE);
  store.delete(UNLOCK_COOKIE);
  store.delete(CEREMONY_COOKIE);
  return new NextResponse(null, { status: 204 });
}
