import Link from "next/link";
import { createServiceClient, getSessionUser } from "@/lib/supabase-server";
import DataTable from "@/components/DataTable";
import { AccountStatusBadge } from "@/components/moderation/Badges";
import { fetchAllReputations, ratingLabel, reputationByProvider } from "@/lib/reputation";
import { RoleToggle } from "./RoleToggle";
import { FilterLink, FilterResults, FilterScope } from "@/components/FilterTransition";
import PersonAvatar from "@/components/PersonAvatar";
import { maskMediaUrl } from "@/lib/media-link";
import {
  ACTIVITY_LABELS,
  ACTIVITY_MEANING,
  ACTIVITY_ORDER,
  ACTIVITY_STYLES,
  activityState,
  agoLabel,
  isActivityState,
  lastActiveAt,
  type ActivityState,
} from "@/lib/activity";

type UserRow = {
  id: string;
  name: string | null;
  email: string | null;
  avatar_url?: string | null;
  profile_image?: string | null;
  phone_number: string | null;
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

function fmtDate(iso: string | null) {
  if (!iso) return "—";
  return new Date(iso).toLocaleDateString("en-KE", {
    day: "2-digit",
    month: "short",
    year: "numeric",
  });
}

/**
 * A count in a table cell.
 *
 * Zero is rendered muted and un-adorned: the point of the column is to let a
 * reader find the rows that have activity, and wrapping every nought in a
 * tinted pill buries them.
 */
function Count({ n }: { n: number }) {
  return (
    <span
      className={
        n > 0
          ? "tabular-nums font-medium text-gray-900"
          : "tabular-nums text-gray-400"
      }
    >
      {n}
    </span>
  );
}

export default async function UsersPage({ searchParams }: { searchParams: Promise<{ activity?: string }> }) {
  const { activity: activityParam } = await searchParams;
  const activityFilter = isActivityState(activityParam) ? activityParam : null;
  const [{ rows: users, error: usersError }, postCounts, sessionUser, reps, states] = await Promise.all([
    getUsers(),
    getPostCounts(),
    getSessionUser(),
    fetchAllReputations(),
    getAccountStates(),
  ]);

  const currentUserEmail = sessionUser?.email ?? "";
  // Server-derived reputation (same source as the mobile app) — the users.*
  // stat columns are dead and must not be read.
  const repMap = reputationByProvider(reps);

  type EnrichedUser = UserRow & { requests: number; offers: number; activity: ActivityState; lastActive: number | null };

  const now = Date.now();
  const everyone: EnrichedUser[] = users
    .map((u) => ({
      ...u,
      requests: postCounts[u.id]?.requests ?? 0,
      offers: postCounts[u.id]?.offers ?? 0,
      activity: activityState(u, now),
      lastActive: lastActiveAt(u),
    }))
    // Most recently active first — the people using Help24 right now lead.
    .sort((a, b) => (b.lastActive ?? -1) - (a.lastActive ?? -1));

  const counts = Object.fromEntries(ACTIVITY_ORDER.map((s) => [s, everyone.filter((u) => u.activity === s).length])) as Record<ActivityState, number>;
  const rows = activityFilter ? everyone.filter((u) => u.activity === activityFilter) : everyone;
  const adminCount = everyone.filter((r) => r.role === "admin").length;

  const columns = [
    {
      key: "name",
      label: "User",
      render: (r: EnrichedUser) => (
        <div className="flex items-center gap-3">
          <PersonAvatar name={r.name || r.email} src={maskMediaUrl(r.avatar_url || r.profile_image || null)} size={32} />
          <div className="min-w-0">
            <Link href={`/dashboard/users/${encodeURIComponent(r.id)}`} className="font-medium text-gray-900 hover:underline">{r.name || "—"}</Link>
            <p className="text-xs text-gray-400">{r.email || r.id.slice(0, 12)}</p>
          </div>
        </div>
      ),
    },
    {
      key: "phone_number",
      label: "Phone",
      render: (r: EnrichedUser) => <span>{r.phone_number || "—"}</span>,
    },
    {
      key: "requests",
      label: "Requests",
      // A badge is for something worth noticing, and a zero is not. Eighteen
      // rows of tinted pills each containing "0" is thirty-six pieces of
      // chrome carrying no information; the count reads better as a figure,
      // and a real one then stands out on its own.
      render: (r: EnrichedUser) => <Count n={r.requests} />,
    },
    {
      key: "offers",
      label: "Offers",
      render: (r: EnrichedUser) => <Count n={r.offers} />,
    },
    {
      key: "completed_jobs",
      label: "Jobs Done",
      render: (r: EnrichedUser) => <span>{repMap.get(r.id)?.completed_jobs ?? 0}</span>,
    },
    {
      key: "avg_rating",
      label: "Rating",
      render: (r: EnrichedUser) => {
        const label = ratingLabel(repMap.get(r.id));
        // "New" was amber-adjacent and repeated on every row — a colour that
        // said "look here" about the one value every row shared. It is muted
        // now, so a real rating is the thing that catches the eye.
        return label ? (
          <span className="text-gray-900 font-medium tabular-nums">{label}</span>
        ) : (
          <span className="text-gray-400 text-xs">New</span>
        );
      },
    },
    {
      key: "created_at",
      label: "Joined",
      render: (r: EnrichedUser) => (
        <span className="text-gray-500">{fmtDate(r.created_at)}</span>
      ),
    },
    {
      key: "activity",
      label: "Activity",
      // How recently they actually USED the app (heartbeat or sign-in), not
      // whether they are allowed to — that is the Account column.
      render: (r: EnrichedUser) => (
        <span
          className="inline-flex flex-col gap-0.5"
          title={r.lastActive ? `${ACTIVITY_MEANING[r.activity]} · ${new Date(r.lastActive).toLocaleString("en-KE")}` : ACTIVITY_MEANING[r.activity]}
        >
          <span className={`badge ${ACTIVITY_STYLES[r.activity]} whitespace-nowrap`}>
            {r.activity === "online" && <span className="inline-block w-1.5 h-1.5 rounded-full bg-current mr-1 align-middle animate-pulse" aria-hidden="true" />}
            {ACTIVITY_LABELS[r.activity]}
          </span>
          {r.activity !== "online" && r.activity !== "never" && (
            <span className="text-[11px] text-gray-400 tabular-nums">{agoLabel(r.lastActive, now)}</span>
          )}
        </span>
      ),
    },
    {
      key: "role",
      label: "Role",
      render: (r: EnrichedUser) => (
        <RoleToggle
          userId={r.id}
          userEmail={r.email ?? ""}
          initialRole={r.role ?? "user"}
          currentUserEmail={currentUserEmail}
        />
      ),
    },
    {
      key: "account_status",
      label: "Account",
      // Read-only. Warnings, suspensions and bans are decisions with a reason
      // and an audit record, made in Trust & Safety — never a one-click toggle.
      render: (r: EnrichedUser) => (
        <Link
          href={`/dashboard/trust-safety/users/${encodeURIComponent(r.id)}`}
          className="inline-flex items-center gap-1.5 group"
          title="Open this account in Trust & Safety"
        >
          {states ? (
            <AccountStatusBadge status={states.get(r.id) ?? "active"} />
          ) : (
            <span className="badge bg-gray-100 text-gray-500" title="Moderation status could not be read">
              Unknown
            </span>
          )}
          <span className="text-[11px] text-gray-400 group-hover:text-info-700">Review →</span>
        </Link>
      ),
    },
  ];

  const pill = "px-3 py-1.5 rounded-lg text-xs font-semibold border whitespace-nowrap";
  const off = `${pill} bg-surface text-gray-600 border-gray-200`;
  const on = `${pill} bg-gray-900 text-on-action border-gray-900`;

  return (
    <FilterScope>
    <div className="space-y-6">
      <p className="text-gray-500 text-sm">
        {everyone.length} users · {adminCount} admin{adminCount !== 1 ? "s" : ""}
        {activityFilter && <> · showing {rows.length} {ACTIVITY_LABELS[activityFilter].toLowerCase()}</>}
      </p>

      {/* Who is actually using Help24 — each count filters the table. */}
      <nav aria-label="Filter by activity" className="flex gap-2 flex-wrap">
        <FilterLink href="/dashboard/users" active={!activityFilter} className={off} activeClassName={on}>
          All <span className="tabular-nums opacity-70">{everyone.length}</span>
        </FilterLink>
        {ACTIVITY_ORDER.filter((s) => counts[s] > 0).map((s) => (
          <FilterLink
            key={s}
            href={`/dashboard/users?activity=${s}`}
            active={activityFilter === s}
            className={off}
            activeClassName={on}
          >
            <span title={ACTIVITY_MEANING[s]}>
              {ACTIVITY_LABELS[s]} <span className="tabular-nums opacity-70">{counts[s]}</span>
            </span>
          </FilterLink>
        ))}
      </nav>

      {/* A failed read is said out loud, never shown as an empty table. The
          provider's own message goes to the server log, not the screen. */}
      {usersError && (
        <div className="p-4 rounded-lg bg-red-50 border border-red-200 text-red-700 text-sm">
          <p className="font-semibold">Couldn&apos;t load members right now.</p>
          <p className="mt-1 text-xs text-red-500">Reload to try again. If it keeps happening, the details are in the server log.</p>
        </div>
      )}

      <FilterResults>
        <DataTable columns={columns} rows={rows} emptyMessage="No users in this view." />
      </FilterResults>
    </div>
    </FilterScope>
  );
}
