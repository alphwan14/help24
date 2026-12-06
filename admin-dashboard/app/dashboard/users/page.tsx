import { Suspense } from "react";
import { createServiceClient, getSessionUser } from "@/lib/supabase-server";
import { fetchAllReputations, ratingLabel, reputationByProvider } from "@/lib/reputation";
import { maskMediaUrl } from "@/lib/media-link";
import { activityState, lastActiveAt } from "@/lib/activity";
import UsersView, { type MemberRow } from "./UsersView";

// Members change by the minute (who is online): never a cached render.
export const dynamic = "force-dynamic";

type UserRow = {
  id: string;
  name: string | null;
  email: string | null;
  avatar_url?: string | null;
  profile_image?: string | null;
  phone_number: string | null;
  phone?: string | null;
  profession?: string | null;
  is_verified?: boolean | null;
  role: string | null;
  created_at: string;
  last_login: string | null;
  is_banned: boolean | null;
  [key: string]: unknown;
};

async function getUsers(): Promise<{ rows: UserRow[]; error: string | null }> {
  const db = createServiceClient();

  const { data, error } = await db
    .from("users")
    .select("*")                          // select * — never silently fails on missing columns
    .order("created_at", { ascending: false });

  console.log("[Users] count:", data?.length ?? 0);
  if (error) console.error("[Users] ERROR:", error.message, error.details);

  return {
    rows: (data ?? []) as UserRow[],
    error: error ? `${error.message} (${error.code})` : null,
  };
}

async function getPostCounts(): Promise<Record<string, { requests: number; offers: number }>> {
  const db = createServiceClient();
  const { data, error } = await db.from("posts").select("author_user_id, type");

  if (error) console.error("[Users/posts] ERROR:", error.message);

  const counts: Record<string, { requests: number; offers: number }> = {};
  for (const p of data ?? []) {
    const uid = p.author_user_id;
    if (!uid) continue;
    if (!counts[uid]) counts[uid] = { requests: 0, offers: 0 };
    if (p.type === "request") counts[uid].requests++;
    if (p.type === "offer") counts[uid].offers++;
  }
  return counts;
}

/**
 * Account standing, from the moderation view (migration 114) — the same
 * derivation the backend enforces from. `null` means the read failed, which
 * is shown as unknown rather than as "Active": an unreadable status is not a
 * clean record.
 */
async function getAccountStates(): Promise<Map<string, string> | null> {
  const db = createServiceClient();
  const { data, error } = await db.from("moderation_account_state").select("user_id, account_status");
  if (error) {
    console.error("[Users/status] ERROR:", error.message);
    return null;
  }
  return new Map((data ?? []).map((r) => [r.user_id as string, r.account_status as string]));
}

/**
 * Users: every member, as people (photo, contact, what they have done, when
 * they were last seen), with views, search and a ⋯ menu per person. The page
 * reads what it always read; UsersView filters and sorts in the browser.
 */
export default async function UsersPage() {
  const [{ rows: users, error: usersError }, postCounts, sessionUser, reps, states] = await Promise.all([
    getUsers(),
    getPostCounts(),
    getSessionUser(),
    fetchAllReputations(),
    getAccountStates(),
  ]);

  // Server-derived reputation (same source as the mobile app): the users.*
  // stat columns are dead and must not be read.
  const repMap = reputationByProvider(reps);
  const now = Date.now();

  const members: MemberRow[] = users.map((u) => ({
    id: u.id,
    name: u.name?.trim() || null,
    email: u.email,
    phone: u.phone_number?.trim() || u.phone?.trim() || null,
    // Photos open under admin.help24.co.ke, never a storage address.
    photo: maskMediaUrl(u.avatar_url || u.profile_image || null),
    role: u.role ?? "user",
    profession: u.profession?.trim() || null,
    verified: u.is_verified === true,
    createdAt: u.created_at,
    activity: activityState(u, now),
    lastActive: lastActiveAt(u),
    requests: postCounts[u.id]?.requests ?? 0,
    offers: postCounts[u.id]?.offers ?? 0,
    jobs: repMap.get(u.id)?.completed_jobs ?? 0,
    rating: ratingLabel(repMap.get(u.id)) || null,
    // An unreadable status is unknown, never shown as a clean record.
    accountStatus: states ? (states.get(u.id) ?? "active") : null,
  }));

  return (
    <Suspense>
      <UsersView members={members} now={now} currentUserEmail={sessionUser?.email ?? ""} loadError={!!usersError} />
    </Suspense>
  );
}
