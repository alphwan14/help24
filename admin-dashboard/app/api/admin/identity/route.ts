import { NextResponse } from "next/server";
import { getCurrentAdmin } from "@/lib/api";
import { adminPhoto, rememberGreetingName } from "@/lib/greeting-cookie";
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
      avatar_url: maskMediaUrl(await adminPhoto()),
    });
  } catch {
    return NextResponse.json({ connected: false });
  }
}
