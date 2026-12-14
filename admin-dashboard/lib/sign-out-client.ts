"use client";

import { getSupabaseBrowser } from "@/lib/supabase-browser";

/**
 * Sign out of both identities: the arbitration bearer cookie first, then the
 * Supabase session. Clearing only one leaves the other active (split brain).
 * Neither goes through Next's router, whose queued navigations once left
 * "Signing out" hanging; a full page load also drops the dashboard from memory.
 *
 * Used by Sign out in the sidebar and by the 30-minute idle limit (AdminShell),
 * which lands on the sign-in page with a reason.
 *
 * THIS BROWSER ONLY (scope "local"). The default, "global", ended the admin's
 * sign-in on every device: the laptop's idle limit signed the phone out too,
 * and an installed console on the phone kept losing its session for no reason
 * the admin could see. Each device ends its own session; Supabase still
 * revokes this one's refresh token.
 */
export async function signOutOfConsole(next = "/login") {
  try {
    // The role AdminShell remembers for a fast first paint goes with the session.
    localStorage.removeItem("h24_admin_identity");
  } catch {
    /* private mode */
  }
  try {
    await fetch("/api/admin/session", { method: "DELETE" });
  } catch {
    /* still end the Supabase session */
  }
  try {
    await getSupabaseBrowser().auth.signOut({ scope: "local" });
  } finally {
    window.location.assign(next);
  }
}
