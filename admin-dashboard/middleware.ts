import { NextRequest, NextResponse } from "next/server";
import { createMiddlewareClient } from "@/lib/supabase-middleware";
import { resolveAdminAccess, resolveAdminIdentity, type AccessDenial } from "@/lib/admin-identity";
import { DASHBOARD_HOME } from "@/lib/routes";
import { isPartnerHost } from "@/lib/partners/hosts";
import { resolvePartnerAccess } from "@/lib/partners/access";
import { signedInAt } from "@/lib/session-limits";
import { decideSession, safeNext, type SessionVerdict } from "@/lib/device-trust-policy";
import { DEVICE_COOKIE, UNLOCK_COOKIE, UNLOCK_COOKIE_MAX_AGE, cookieOptions, readDevice, readUnlock, writeUnlock } from "@/lib/device-trust";

/**
 * The partner portal (partners.help24.co.ke) — the same app, a different
 * host. Every path there is served from app/partners/* ("/members" →
 * "/partners/members"), and nothing else in the app is reachable from it.
 * Signed-in partners only, except the sign-in, invitation and password-reset
 * pages (the reset link's /auth/callback and /auth/continue, and
 * /reset-password, which reads its own recovery session). Partner
 * logins are linked in partner_logins, never given the admin role, so the
 * admin gate below refuses them even on the admin host.
 */
const PARTNER_PUBLIC = new Set(["/login", "/accept", "/auth/callback", "/auth/continue", "/reset-password"]);

async function partnerMiddleware(request: NextRequest): Promise<NextResponse> {
  let external = request.nextUrl.pathname;
  if (external === "/partners" || external.startsWith("/partners/")) external = external.slice("/partners".length) || "/";
  const internal = request.nextUrl.clone();
  internal.pathname = external === "/" ? "/partners" : `/partners${external}`;

  const response = NextResponse.rewrite(internal, { request });
  const supabase = createMiddlewareClient(request, response);
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (PARTNER_PUBLIC.has(external)) return response;
  if (!user) return NextResponse.redirect(new URL("/login", request.url));
  const access = await resolvePartnerAccess(user.id);
  if (!access.ok) {
    console.log(`[Partner Check] DENIED subject=${user.id} (${access.reason})`);
    return NextResponse.redirect(new URL(`/login?error=${access.reason}`, request.url));
  }
  return response;
}

/** What the admin gate below has always covered; everything else passes. */
function isAdminGated(pathname: string): boolean {
  return (
    pathname === "/login" ||
    pathname === "/unlock" ||
    pathname === "/accept-invite" ||
    pathname === "/dashboard" ||
    pathname.startsWith("/dashboard/")
  );
}

/** The ?error= the login page explains for each refusal (app/login/page.tsx). */
const DENIAL_PARAM: Record<AccessDenial, string> = {
  unlinked: "not-linked",
  not_admin: "unauthorized",
  unavailable: "unavailable",
};

/**
 * Server-Timing for the admin gate: the session check (`auth`), the identity
 * lookup (`gate`) and the whole of middleware (`mw`). Visible in DevTools →
 * Network → Timing and to `performance.getEntriesByType("resource")`, so a slow
 * navigation can be attributed to the gate or ruled out without guessing.
 * Durations only — nothing about who the admin is.
 */
function withTiming<T extends NextResponse>(res: T, t: { start: number; auth?: number; gate?: number }): T {
  const parts = [
    t.auth != null && `auth;dur=${t.auth.toFixed(1)};desc="session check"`,
    t.gate != null && `gate;dur=${t.gate.toFixed(1)};desc="admin identity"`,
    `mw;dur=${(performance.now() - t.start).toFixed(1)};desc="middleware"`,
  ].filter(Boolean);
  res.headers.set("Server-Timing", parts.join(", "));
  return res;
}

/** lib/api.ts ADMIN_TOKEN_COOKIE (that module is server-only, not for middleware). */
const ADMIN_TOKEN_COOKIE = "h24_admin_token";
/** lib/greeting-cookie.ts GREETING_NAME_COOKIE (also server-only). */
const GREETING_NAME_COOKIE = "h24_admin_greet";
/** lib/greeting-cookie.ts ADMIN_PHOTO_COOKIE. */
const ADMIN_PHOTO_COOKIE = "h24_admin_photo";

/**
 * How long this sign-in may stay open (lib/session-limits.ts, and on a trusted
 * phone lib/device-trust-policy.ts). Reads the session's own sign-in time and
 * the trusted-phone cookies; signs nothing.
 */
async function sessionVerdict(
  supabase: ReturnType<typeof createMiddlewareClient>,
  user: { id: string; last_sign_in_at?: string | null },
  request: NextRequest,
): Promise<SessionVerdict> {
  const { data } = await supabase.auth.getSession();
  const signedIn = signedInAt(data.session?.access_token) ?? (user.last_sign_in_at ? Date.parse(user.last_sign_in_at) : null);
  const [device, unlock] = await Promise.all([
    readDevice(request.cookies.get(DEVICE_COOKIE)?.value),
    readUnlock(request.cookies.get(UNLOCK_COOKIE)?.value),
  ]);
  return decideSession({ userId: user.id, signedIn, device, unlock });
}

/**
 * Past the limit: end this browser's Supabase session and the console's admin
 * cookie, and send them to sign in. A trusted phone keeps its passkey (the
 * h24_device cookie), so the next sign-in there stays trusted.
 */
async function signOutExpired(
  supabase: ReturnType<typeof createMiddlewareClient>,
  verdict: SessionVerdict,
  request: NextRequest,
  response: NextResponse,
): Promise<NextResponse> {
  console.log(`[Admin Check] Session past its ${verdict.trusted ? "30-day" : "12-hour"} limit: signing out`);
  await supabase.auth.signOut({ scope: "local" });
  const reason = verdict.trusted ? "session-limit-trusted" : "session-limit";
  const redirect = NextResponse.redirect(new URL(`/login?error=${reason}`, request.url));
  for (const c of response.cookies.getAll()) redirect.cookies.set(c);
  redirect.cookies.delete(ADMIN_TOKEN_COOKIE);
  redirect.cookies.delete(GREETING_NAME_COOKIE);
  redirect.cookies.delete(ADMIN_PHOTO_COOKIE);
  redirect.cookies.delete(UNLOCK_COOKIE);
  return redirect;
}

/**
 * A trusted phone that is locked goes to /unlock, which comes back here. The
 * admin cookie is dropped on the way, so nothing the console holds works while
 * it is locked; the shell restores it after the unlock.
 */
function toUnlock(request: NextRequest, response: NextResponse): NextResponse {
  const next = safeNext(request.nextUrl.pathname + request.nextUrl.search);
  const redirect = NextResponse.redirect(new URL(`/unlock?next=${encodeURIComponent(next)}`, request.url));
  for (const c of response.cookies.getAll()) redirect.cookies.set(c);
  redirect.cookies.delete(ADMIN_TOKEN_COOKIE);
  return redirect;
}

/** Write back an unlock whose activity time moved (or a fresh sign-in's first). */
async function renewUnlock(verdict: SessionVerdict, response: NextResponse): Promise<void> {
  if (!verdict.trusted || verdict.expired || verdict.locked || !verdict.renew) return;
  const token = await writeUnlock(verdict.renew);
  if (token) response.cookies.set(UNLOCK_COOKIE, token, cookieOptions(UNLOCK_COOKIE_MAX_AGE));
}

export async function middleware(request: NextRequest) {
  if (isPartnerHost(request.headers.get("host"))) return partnerMiddleware(request);
  // The portal's pages never exist on the admin host.
  const path = request.nextUrl.pathname;
  if (path === "/partners" || path.startsWith("/partners/")) return new NextResponse("Not found", { status: 404 });
  if (!isAdminGated(path)) return NextResponse.next();

  const timing: { start: number; auth?: number; gate?: number } = { start: performance.now() };
  const response = NextResponse.next({ request });
  const supabase = createMiddlewareClient(request, response);

  const {
    data: { user },
  } = await supabase.auth.getUser();
  timing.auth = performance.now() - timing.start;

  const pathname = request.nextUrl.pathname;

  // ── Public routes ─────────────────────────────────────────────────────────
  // /accept-invite is public — the invite token is the authorization. It is
  // matched only so the getUser() above can refresh and WRITE the session
  // cookies: the page reads the session to send an already-signed-in admin
  // past a used invitation, and a refresh it could not persist would spend
  // the refresh token and get the session revoked on reuse.
  if (pathname === "/accept-invite") return response;

  // The lock screen of a trusted phone: only for a signed-in admin whose phone
  // is trusted and locked. Anyone else is sent where they belong.
  if (pathname === "/unlock") {
    if (!user) return NextResponse.redirect(new URL("/login", request.url));
    const verdict = await sessionVerdict(supabase, user, request);
    if (verdict.expired) return signOutExpired(supabase, verdict, request, response);
    if (!verdict.trusted) return NextResponse.redirect(new URL(DASHBOARD_HOME, request.url));
    if (!verdict.locked) {
      const open = NextResponse.redirect(new URL(safeNext(request.nextUrl.searchParams.get("next")), request.url));
      for (const c of response.cookies.getAll()) open.cookies.set(c);
      await renewUnlock(verdict, open);
      return open;
    }
    return response;
  }

  if (pathname === "/login") {
    // Redirect already-logged-in admins straight to dashboard
    if (user) {
      const verdict = await sessionVerdict(supabase, user, request);
      if (verdict.expired) return signOutExpired(supabase, verdict, request, response);
      const identity = await resolveAdminIdentity(user.id);
      console.log(
        `[Admin Check] subject=${user.id} help24=${identity?.help24UserId ?? "unlinked"} ` +
          `role=${identity?.role ?? "none"} (pre-auth redirect)`
      );
      if (identity?.role === "admin") {
        return NextResponse.redirect(new URL(DASHBOARD_HOME, request.url));
      }
    }
    return response;
  }

  // ── Protected routes ──────────────────────────────────────────────────────
  if (!user) {
    console.log("[Admin Check] No session — redirecting to /login");
    return NextResponse.redirect(new URL("/login", request.url));
  }

  const verdict = await sessionVerdict(supabase, user, request);
  if (verdict.expired) return withTiming(await signOutExpired(supabase, verdict, request, response), timing);
  if (verdict.trusted && verdict.locked) return withTiming(toUnlock(request, response), timing);

  // Resolved from the session's auth.users id via user_auth_identities, NOT from
  // the session's email. The email path made one user-writable string decide who
  // is an admin; see lib/admin-identity.ts for the full reasoning.
  const gateStart = performance.now();
  const access = await resolveAdminAccess(user.id);
  timing.gate = performance.now() - gateStart;
  const ms = `auth=${timing.auth.toFixed(0)}ms gate=${timing.gate.toFixed(0)}ms`;

  if (!access.ok) {
    console.log(`[Admin Check] Access DENIED for subject ${user.id} (${access.reason}) ${ms}`);
    // Every reason denies. The query only chooses what the person is told:
    // a correct password on an unlinked login is not "no admin privileges".
    return withTiming(NextResponse.redirect(new URL(`/login?error=${DENIAL_PARAM[access.reason]}`, request.url)), timing);
  }

  const identity = access.identity;
  console.log(`[Admin Check] Access GRANTED for ${identity.help24UserId} ${ms}`);
  await renewUnlock(verdict, response);
  return withTiming(response, timing);
}

export const config = {
  // Every page and route — the partner host must see them all to keep the
  // rest of the app unreachable from it. Static assets are left out.
  matcher: ["/((?!_next/static|_next/image|.*\\.(?:png|svg|jpg|jpeg|webp|ico|txt)$).*)"],
};
