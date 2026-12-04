import "server-only";
import { cookies } from "next/headers";
import { firstNameFrom } from "./greeting";

/**
 * The first name Overview greets, kept beside the console key so the server
 * can render "Good morning, Lincoln" in the page's first HTML.
 *
 * Before this the name came from GET /api/admin/identity, which asks the
 * backend, AFTER the page had mounted: the page painted, then the greeting
 * arrived a moment later. The name is written wherever the dashboard already
 * learns who the admin is (sign-in, restore, the identity check AdminShell
 * runs on every load) and dropped wherever the console key is dropped, so a
 * second admin in the same browser never sees the first one's name for longer
 * than it takes the shell's identity check to answer.
 *
 * Only a first name: nothing here grants anything, it is display text.
 */
export const GREETING_NAME_COOKIE = "h24_admin_greet";

/** Same lifetime as the console key (lib/arbitration-session.ts). */
const TWELVE_HOURS = 60 * 60 * 12;

/** Route Handlers and Server Actions only (a Server Component cannot set cookies). */
export async function rememberGreetingName(name: string | null | undefined, email: string | null | undefined): Promise<void> {
  const first = firstNameFrom(name, email)?.slice(0, 40);
  const store = await cookies();
  if (!first) {
    store.delete(GREETING_NAME_COOKIE);
    return;
  }
  store.set(GREETING_NAME_COOKIE, first, {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: "/",
    maxAge: TWELVE_HOURS,
  });
}

export async function forgetGreetingName(): Promise<void> {
  (await cookies()).delete(GREETING_NAME_COOKIE);
}

/** For the Overview layout's server render. Null when not known yet. */
export async function greetingName(): Promise<string | null> {
  const v = (await cookies()).get(GREETING_NAME_COOKIE)?.value?.trim();
  return v ? v.slice(0, 40) : null;
}
