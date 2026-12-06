import { NextResponse } from "next/server";
import { resolveAdminAccess } from "@/lib/admin-identity";
import { createSessionWriter, getServerAccessToken } from "@/lib/supabase-server";
import { restoreAdminSession } from "@/lib/api";
import { storeArbitrationToken } from "@/lib/arbitration-session";
import type { GoogleSignInError } from "@/lib/google-sign-in";
import type { ArbitrationIdentity } from "@/lib/arbitration-client";
import { recordSecurityEvent } from "@/lib/security-log";
import { rememberAdminPhoto, rememberGreetingName } from "@/lib/greeting-cookie";
import { maskMediaUrl } from "@/lib/media-link";

export const dynamic = "force-dynamic";

/** The sign-in page's message for each way the admin gate refuses. */
const DENIAL: Record<"unlinked" | "not_admin" | "unavailable", GoogleSignInError> = {
  unlinked: "not-linked",
  not_admin: "google-not-admin",
  unavailable: "unavailable",
};

/**
 * POST /api/admin/google-check → { ok: true, identity } | { ok: false, error }
 *
 * Called by the sign-in page the moment Supabase accepts a Google ID token,
 * before the dashboard opens: is this session a linked Help24 admin? The same
 * gate middleware runs on every request (lib/admin-identity.ts). A session
 * that is not an admin is signed out here — this browser only; the person's
 * other sessions, a partner's portal say, are theirs — so a non-admin's
 * Google sign-in never leaves a dashboard session behind.
 *
 * The page sends the access token it was just given as a Bearer header. The
 * session cookie the browser wrote at the same moment was not always readable
 * here yet on a phone, and this answered "Google sign-in didn't finish" to the
 * first try of a real admin. Supabase verifies the token either way.
 *
 * An admin's console access (the backend key) is set here too, so the
 * dashboard opens straight away instead of behind "Opening the console".
 */
export async function POST(request: Request) {
  const started = performance.now();
  const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
  const supabase = await createSessionWriter();
  const {
    data: { user },
    error,
  } = await supabase.auth.getUser(bearer);
  if (!user) {
    console.log(`[Admin Check] Google check found no session (${bearer ? "token" : "cookie"}): ${error?.message ?? "none"}`);
    return NextResponse.json({ ok: false, error: "google-failed" satisfies GoogleSignInError });
  }

  const access = await resolveAdminAccess(user.id);
  if (access.ok) {
    const identity = await connect(bearer);
    if (identity.connected) {
      await recordSecurityEvent(
        { event: "console.opened", outcome: "success", actorKind: "admin", email: identity.email, role: identity.role, detail: { method: "google", ...timings(request, started) } },
        request.headers,
      );
    }
    return NextResponse.json({ ok: true, identity });
  }

  console.log(`[Admin Check] Google sign-in DENIED for subject ${user.id} (${access.reason})`);
  await recordSecurityEvent(
    { event: "google.refused", outcome: "failure", actorKind: "admin", email: user.email ?? null, detail: { reason: access.reason, method: "google" } },
    request.headers,
  );
  await supabase.auth.signOut({ scope: "local" });
  return NextResponse.json({ ok: false, error: DENIAL[access.reason] });
}

/** Where a Google sign-in spent its time: Supabase accepting the token (the
 *  page measures it) and this check. Durations only. */
function timings(request: Request, started: number): { supabase_ms?: number; check_ms: number } {
  const reported = Number(request.headers.get("x-h24-supabase-ms"));
  const check_ms = Math.round(performance.now() - started);
  return Number.isFinite(reported) && reported >= 0 && reported < 600_000
    ? { supabase_ms: Math.round(reported), check_ms }
    : { check_ms };
}

/** Mint and store the backend key. A failure here is not a refusal: the
 *  dashboard's own restore (AdminShell) tries again on arrival. */
async function connect(bearer: string | undefined): Promise<ArbitrationIdentity> {
  const token = bearer ?? (await getServerAccessToken());
  if (!token) return { connected: false };
  try {
    const result = await restoreAdminSession(token);
    await storeArbitrationToken(result.token);
    await rememberGreetingName(result.name, result.email);
    await rememberAdminPhoto(result.avatar_url);
    return {
      connected: true,
      email: result.email,
      name: result.name,
      role: result.role,
      avatar_url: maskMediaUrl(result.avatar_url ?? null),
    };
  } catch {
    return { connected: false };
  }
}
