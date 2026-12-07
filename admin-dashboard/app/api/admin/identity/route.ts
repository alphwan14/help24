import { NextResponse } from "next/server";
import { getCurrentAdmin } from "@/lib/api";
import { adminPhoto, rememberGreetingName, rememberLookedUpPhoto } from "@/lib/greeting-cookie";
import { httpsUrl, resolveAdminIdentity } from "@/lib/admin-identity";
import { getSessionUser } from "@/lib/supabase-server";
import { maskMediaUrl } from "@/lib/media-link";

export const dynamic = "force-dynamic";

/**
 * GET /api/admin/identity
 *
 * Resolves the arbitration bearer token stored in the h24_admin_token httpOnly
 * cookie and returns the identity it represents. Called client-side from the
 * Sidebar for mismatch detection; the cookie is never exposed to JS.
 *
 * Returns { connected: false } on any failure (no cookie, bad token, backend
 * unreachable) — the Sidebar treats that as "No arbitration access".
 */
export async function GET() {
  try {
    const admin = await getCurrentAdmin();
    if (!admin) {
      return NextResponse.json({ connected: false });
    }
    // Keeps Overview's server-rendered greeting in step with the key's owner.
    await rememberGreetingName(admin.name, admin.email);
    return NextResponse.json({
      connected: true,
      email: admin.email,
      name: admin.name,
      role: admin.role,
      // Kept from sign-in (/admin/me does not know it): the account card's photo.
      avatar_url: maskMediaUrl(await photoForCard()),
    });
  } catch {
    return NextResponse.json({ connected: false });
  }
}

/**
 * The account card's photo: kept from sign-in, or looked up once for a session
 * that has none kept (it started before photos were, or the cookie lapsed).
 * Same order as sign-in: the Help24 profile photo, then the sign-in's (Google).
 */
async function photoForCard(): Promise<string | null> {
  const kept = await adminPhoto();
  if (kept !== undefined) return kept;
  const user = await getSessionUser();
  if (!user) return null;
  const identity = await resolveAdminIdentity(user.id);
  if (!identity) return null; // could not tell: try again next time
  const meta = user.user_metadata as Record<string, unknown> | undefined;
  const photo = identity.photo ?? httpsUrl(meta?.avatar_url) ?? httpsUrl(meta?.picture);
  await rememberLookedUpPhoto(photo);
  return photo;
}
