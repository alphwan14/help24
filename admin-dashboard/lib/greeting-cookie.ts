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

/**
 * The admin's photo for the account card (Sidebar), beside the first name. The
 * backend resolves it at sign-in (their Help24 profile photo, else Google's);
 * /admin/me does not know it, so it is kept here for the identity route.
 */
export const ADMIN_PHOTO_COOKIE = "h24_admin_photo";

/**
 * Stored when the identity route looked the photo up and there is none, so it
 * does not look again on every call. Only that lookup may write it: sign-in
 * hands over whatever the backend's restore reply carries, and that reply has
 * not always carried the photo (its controller dropped the field), which left
 * admins with a photo marked as having none. A value that is neither a link
 * nor this marker (the old "none") counts as never looked up.
 */
const NO_PHOTO = "looked-up:none";

const PHOTO_COOKIE_OPTIONS = {
  httpOnly: true,
  secure: process.env.NODE_ENV === "production",
  sameSite: "lax" as const,
  path: "/",
  maxAge: TWELVE_HOURS,
};

function photoLink(url: string | null | undefined): string | null {
  const v = (url ?? "").trim();
  return /^https:\/\/\S+$/.test(v) && v.length <= 1500 ? v : null;
}

/**
 * At sign-in: keep the photo the backend sent. Without one, forget any kept
 * value so the identity route looks it up; an empty reply is not "no photo".
 */
export async function rememberAdminPhoto(url: string | null | undefined): Promise<void> {
  const store = await cookies();
  const link = photoLink(url);
  if (link) store.set(ADMIN_PHOTO_COOKIE, link, PHOTO_COOKIE_OPTIONS);
  else store.delete(ADMIN_PHOTO_COOKIE);
}

/** After the identity route's own lookup: the photo, or that there is none. */
export async function rememberLookedUpPhoto(url: string | null): Promise<void> {
  (await cookies()).set(ADMIN_PHOTO_COOKIE, photoLink(url) ?? NO_PHOTO, PHOTO_COOKIE_OPTIONS);
}

/**
 * The photo kept for this session: a link, null when it was looked up and
 * there is none, or undefined when it was never looked up.
 */
export async function adminPhoto(): Promise<string | null | undefined> {
  const v = (await cookies()).get(ADMIN_PHOTO_COOKIE)?.value?.trim();
  if (v === NO_PHOTO) return null;
  return v && /^https:\/\//.test(v) ? v : undefined;
}

/** For the Overview layout's server render. Null when not known yet. */
export async function greetingName(): Promise<string | null> {
  const v = (await cookies()).get(GREETING_NAME_COOKIE)?.value?.trim();
  return v ? v.slice(0, 40) : null;
}
