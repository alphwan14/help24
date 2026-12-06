"use client";

import Link from "next/link";
import { usePathname, useRouter, useSearchParams } from "next/navigation";
import { useMemo, useState, useTransition } from "react";
import PersonAvatar from "@/components/PersonAvatar";
import RowMenu, { copyText, type RowMenuItem } from "@/components/RowMenu";
import Modal from "@/components/moderation/Modal";
import { ACCOUNT_STATUS_LABELS, ACCOUNT_STATUS_STYLES } from "@/lib/moderation-labels";
import { ACTIVITY_LABELS, ACTIVITY_MEANING, ACTIVITY_ORDER, agoLabel, type ActivityState } from "@/lib/activity";
import { updateUserRole } from "./actions";

/**
 * Users (owner's redesign, stage 2, 2026-12-07): people, not a spreadsheet.
 *
 *   left   views (Everyone, Active this week, Providers, Admins, New this
 *          week, Needs review) and activity bands, each with its count
 *   top    search across name, email, phone and member ID, and a sort
 *   rows   photo (a green dot when the app is open), name, Admin / Verified,
 *          contact, what they have done on Help24, when they were last seen,
 *          and a ⋯ menu: Open profile, Review in Trust & Safety, copy email,
 *          phone or ID, Make / Remove admin (confirmed: it was a one-click
 *          button on every row of the old table)
 *
 * Everything is filtered here, in the browser: the page already holds every
 * member, and search answers as you type. The view, sort and search are in the
 * address, so a view can be shared or bookmarked.
 */

export type MemberRow = {
  id: string;
  name: string | null;
  email: string | null;
  phone: string | null;
  photo: string | null;
  role: string;
  profession: string | null;
  verified: boolean;
  createdAt: string;
  activity: ActivityState;
  lastActive: number | null;
  requests: number;
  offers: number;
  jobs: number;
  rating: string | null;
  /** From the moderation view; null when it could not be read. */
  accountStatus: string | null;
};

type View = "all" | "active" | "providers" | "admins" | "new" | "review" | ActivityState;
type Sort = "recent" | "newest" | "name";

const DAY = 86_400_000;

const VIEWS: Array<{ id: View; name: string; test: (m: MemberRow, now: number) => boolean }> = [
  { id: "all", name: "Everyone", test: () => true },
  { id: "active", name: "Active this week", test: (m) => m.activity === "online" || m.activity === "today" || m.activity === "week" },
  { id: "providers", name: "Providers", test: (m) => m.offers > 0 || m.jobs > 0 },
  { id: "admins", name: "Admins", test: (m) => m.role === "admin" },
  { id: "new", name: "New this week", test: (m, now) => now - Date.parse(m.createdAt) < 7 * DAY },
  { id: "review", name: "Needs review", test: (m) => !!m.accountStatus && m.accountStatus !== "active" },
];

function isView(v: string | null): v is View {
  return !!v && (VIEWS.some((x) => x.id === v) || (ACTIVITY_ORDER as string[]).includes(v));
}

function viewTest(v: View): (m: MemberRow, now: number) => boolean {
  const named = VIEWS.find((x) => x.id === v);
  return named ? named.test : (m) => m.activity === v;
}

function viewName(v: View): string {
  return VIEWS.find((x) => x.id === v)?.name ?? ACTIVITY_LABELS[v as ActivityState];
}

const SORTS: Array<{ id: Sort; name: string }> = [
  { id: "recent", name: "Recently active" },
  { id: "newest", name: "Newest" },
  { id: "name", name: "Name" },
];

function matches(m: MemberRow, q: string): boolean {
  if (!q) return true;
  const digits = q.replace(/\D/g, "");
  const hay = `${m.name ?? ""} ${m.email ?? ""} ${m.profession ?? ""} ${m.id}`.toLowerCase();
  if (hay.includes(q.toLowerCase())) return true;
  // Phones are typed every way: 0712…, +254 712…, 254712….
  const phone = (m.phone ?? "").replace(/\D/g, "");
  return digits.length >= 4 && (phone.includes(digits) || phone.includes(digits.replace(/^0/, "")));
}

export default function UsersView({
  members,
  now,
  currentUserEmail,
  loadError,
}: {
  members: MemberRow[];
  now: number;
  currentUserEmail: string;
  loadError: boolean;
}) {
  const router = useRouter();
  const pathname = usePathname();
  const params = useSearchParams();
  const rawView = params.get("view") ?? params.get("activity");
  const view: View = isView(rawView) ? rawView : "all";
  const sort: Sort = params.get("sort") === "newest" || params.get("sort") === "name" ? (params.get("sort") as Sort) : "recent";
  const [q, setQ] = useState(params.get("q") ?? "");
  const [notice, setNotice] = useState<string | null>(null);

  const setParam = (changes: Record<string, string | null>) => {
    const next = new URLSearchParams(params.toString());
    next.delete("activity");
    for (const [k, v] of Object.entries(changes)) {
      if (v) next.set(k, v);
      else next.delete(k);
    }
    const s = next.toString();
    router.replace(`${pathname}${s ? `?${s}` : ""}`, { scroll: false });
  };

  const counts = useMemo(() => {
    const c = new Map<View, number>();
    for (const v of [...VIEWS.map((x) => x.id), ...ACTIVITY_ORDER] as View[]) {
      const t = viewTest(v);
      c.set(v, members.filter((m) => t(m, now)).length);
    }
    return c;
  }, [members, now]);

  const shown = useMemo(() => {
    const t = viewTest(view);
    const list = members.filter((m) => t(m, now) && matches(m, q.trim()));
    const byName = (a: MemberRow, b: MemberRow) => (a.name || a.email || "~").localeCompare(b.name || b.email || "~");
    if (sort === "name") list.sort(byName);
    else if (sort === "newest") list.sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt));
    else list.sort((a, b) => (b.lastActive ?? -1) - (a.lastActive ?? -1));
    return list;
  }, [members, view, sort, q, now]);

  const item = "flex items-center justify-between gap-3 rounded-lg px-3 h-9 text-[13.5px] transition-colors whitespace-nowrap";
  const off = `${item} text-gray-600 hover:bg-surface hover:text-gray-900`;
  const on = `${item} bg-surface font-semibold text-gray-900`;
  const ViewLink = ({ v, name }: { v: View; name: string }) => (
    <button type="button" onClick={() => setParam({ view: v === "all" ? null : v })} className={view === v ? on : off} aria-current={view === v ? "page" : undefined} title={(ACTIVITY_MEANING as Record<string, string>)[v]}>
      <span>{name}</span>
      <span className={`tabular-nums text-[12px] ${view === v ? "text-gray-900" : "text-gray-400"}`}>{counts.get(v) ?? 0}</span>
    </button>
  );

  return (
    <div className="grid grid-cols-1 gap-6 lg:grid-cols-[208px_minmax(0,1fr)]">
      <nav aria-label="Member views" className="min-w-0 space-y-5" data-testid="users-views">
        <div className="-mx-1 flex gap-1 overflow-x-auto px-1 pb-1 lg:mx-0 lg:block lg:space-y-0.5 lg:overflow-visible lg:px-0 lg:pb-0 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
          {VIEWS.filter((v) => v.id === "all" || (counts.get(v.id) ?? 0) > 0 || v.id === view).map((v) => (
            <ViewLink key={v.id} v={v.id} name={v.name} />
          ))}
        </div>
        <div>
          <p className="px-3 pb-1.5 text-[11px] font-medium text-gray-500">By activity</p>
          <div className="-mx-1 flex gap-1 overflow-x-auto px-1 pb-1 lg:mx-0 lg:block lg:space-y-0.5 lg:overflow-visible lg:px-0 lg:pb-0 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
            {ACTIVITY_ORDER.filter((s) => (counts.get(s) ?? 0) > 0 || s === view).map((s) => (
              <ViewLink key={s} v={s} name={ACTIVITY_LABELS[s]} />
            ))}
          </div>
        </div>
      </nav>

      <section className="min-w-0 space-y-4" aria-labelledby="users-title">
        <div className="flex flex-wrap items-end justify-between gap-3">
          <div className="min-w-0">
            <h2 id="users-title" className="text-[17px] font-semibold leading-tight text-gray-900">
              {viewName(view)}
            </h2>
            <p className="mt-0.5 text-[13px] text-gray-500">
              {shown.length} {shown.length === 1 ? "member" : "members"}
              {q.trim() ? ` matching "${q.trim()}"` : ""}
              {view === "all" && !q.trim() ? ` · ${counts.get("admins") ?? 0} ${(counts.get("admins") ?? 0) === 1 ? "admin" : "admins"}` : ""}
            </p>
          </div>
          <div className="flex w-full flex-wrap items-center gap-2 sm:w-auto">
            <div className="relative w-full sm:w-72">
              <svg className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-gray-400" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2} aria-hidden>
                <path strokeLinecap="round" strokeLinejoin="round" d="M21 21l-4.35-4.35M10.5 18a7.5 7.5 0 100-15 7.5 7.5 0 000 15z" />
              </svg>
              <input
                type="search"
                value={q}
                onChange={(e) => {
                  setQ(e.target.value);
                  setParam({ q: e.target.value.trim() || null });
                }}
                placeholder="Search name, email, phone, ID"
                aria-label="Search members"
                className="input h-10 pl-9 text-[13.5px]"
                maxLength={100}
              />
            </div>
            <label className="flex items-center gap-2 text-[13px] text-gray-500">
              <span className="sr-only sm:not-sr-only">Sort</span>
              <select value={sort} onChange={(e) => setParam({ sort: e.target.value === "recent" ? null : e.target.value })} className="input h-10 w-auto py-0 pr-8 text-[13.5px]">
                {SORTS.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </select>
            </label>
          </div>
        </div>

        {loadError && (
          <p role="alert" className="rounded-xl bg-critical-50 px-4 py-3 text-sm text-critical-700">
            Couldn&apos;t load members right now. Reload to try again; the details are in the server log.
          </p>
        )}
        {notice && (
          <p role="status" className="text-[13px] text-gray-600">
            {notice}
          </p>
        )}

        {shown.length === 0 && !loadError ? (
          <div className="py-16 text-center">
            <p className="text-sm font-medium text-gray-700">{q.trim() ? `Nobody matches "${q.trim()}".` : "Nobody in this view."}</p>
            <p className="mt-1 text-[13px] text-gray-400">
              {q.trim() ? "Try part of a name, an email, the last digits of a phone number, or a member ID." : "Members appear here as they join and use Help24."}
            </p>
          </div>
        ) : (
          <ul className="space-y-0.5" data-testid="users-list">
            {shown.map((m) => (
              <MemberItem key={m.id} m={m} now={now} currentUserEmail={currentUserEmail} onNotice={setNotice} />
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}

function MemberItem({
  m,
  now,
  currentUserEmail,
  onNotice,
}: {
  m: MemberRow;
  now: number;
  currentUserEmail: string;
  onNotice: (s: string) => void;
}) {
  const router = useRouter();
  const href = `/dashboard/users/${encodeURIComponent(m.id)}`;
  const display = m.name?.trim() || m.email || "Unnamed member";
  const isAdmin = m.role === "admin";
  const isSelf = !!m.email && m.email.toLowerCase() === currentUserEmail.toLowerCase();
  const [confirming, setConfirming] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [pending, startTransition] = useTransition();

  const work = [
    m.requests > 0 && `${m.requests} ${m.requests === 1 ? "request" : "requests"}`,
    m.offers > 0 && `${m.offers} ${m.offers === 1 ? "offer" : "offers"}`,
    m.jobs > 0 && `${m.jobs} ${m.jobs === 1 ? "job" : "jobs"} done`,
    m.rating && `${m.rating} rating`,
  ].filter(Boolean) as string[];

  const seen =
    m.activity === "online"
      ? "Online now"
      : m.activity === "never"
        ? "Never opened the app"
        : `Active ${agoLabel(m.lastActive, now)}`;
  const seenTone = m.activity === "online" ? "font-medium text-positive-700" : "text-gray-400";

  const copy = (what: string, text: string | null) =>
    text && void copyText(text).then((ok) => onNotice(ok ? `${what} copied.` : "The browser did not allow copying."));

  const items: RowMenuItem[] = [
    { label: "Open profile", onSelect: () => router.push(href) },
    { label: "Review in Trust & Safety", onSelect: () => router.push(`/dashboard/trust-safety/users/${encodeURIComponent(m.id)}`) },
    ...(m.email ? [{ label: "Copy email", onSelect: () => copy("Email", m.email) }] : []),
    ...(m.phone ? [{ label: "Copy phone", onSelect: () => copy("Phone number", m.phone) }] : []),
    { label: "Copy member ID", onSelect: () => copy("Member ID", m.id) },
    {
      label: isAdmin ? "Remove admin" : "Make admin",
      onSelect: () => setConfirming(true),
      danger: isAdmin,
      disabled: isSelf,
      hint: isSelf ? "You cannot change your own role" : undefined,
    },
  ];

  const changeRole = () => {
    setError(null);
    startTransition(async () => {
      const r = await updateUserRole(m.id, isAdmin ? "user" : "admin");
      if (!r.ok) {
        setError(r.message);
        return;
      }
      setConfirming(false);
      onNotice(isAdmin ? `${display} is no longer an admin.` : `${display} is now an admin.`);
      router.refresh();
    });
  };

  return (
    <li className="group relative flex items-start gap-3 rounded-xl px-2 py-3 transition-colors hover:bg-surface sm:px-3">
      <span className="relative mt-0.5 shrink-0">
        <PersonAvatar name={display} src={m.photo} size={40} />
        {m.activity === "online" && (
          <span className="absolute -bottom-0.5 -right-0.5 h-3 w-3 rounded-full bg-positive-500 ring-2 ring-page" aria-label="Online now" />
        )}
      </span>
      <Link href={href} className="min-w-0 flex-1 focus:outline-none after:absolute after:inset-0 after:rounded-xl focus-visible:after:ring-2 focus-visible:after:ring-brand-500">
        <div className="flex items-baseline gap-2">
          <p className="min-w-0 truncate text-sm font-medium text-gray-900">{display}</p>
          {isAdmin && <span className="shrink-0 text-xs font-semibold text-brand-700">Admin</span>}
          {m.verified && <span className="shrink-0 text-xs font-medium text-positive-700">Verified</span>}
          <span className={`ml-auto hidden shrink-0 text-xs sm:inline ${seenTone}`} title={ACTIVITY_MEANING[m.activity]}>
            {seen}
          </span>
        </div>
        <p className="mt-0.5 break-words text-[13px] text-gray-500 sm:truncate">
          {[m.profession, m.email, m.phone].filter(Boolean).join(" · ") || "No contact details"}
        </p>
        <p className="mt-0.5 flex flex-wrap items-center gap-x-2 text-[12.5px] text-gray-400">
          {work.length > 0 ? <span className="text-gray-600">{work.join(" · ")}</span> : <span>Nothing posted yet</span>}
          <span aria-hidden="true">·</span>
          <span className="whitespace-nowrap">Joined {new Date(m.createdAt).toLocaleDateString("en-KE", { day: "numeric", month: "short", year: "numeric" })}</span>
          <span className={`whitespace-nowrap sm:hidden ${seenTone}`}>
            <span aria-hidden="true" className="mr-2 text-gray-400">·</span>
            {seen}
          </span>
          {m.accountStatus && m.accountStatus !== "active" && (
            <span className={`badge ${ACCOUNT_STATUS_STYLES[m.accountStatus] ?? "bg-gray-100 text-gray-600"}`}>
              {ACCOUNT_STATUS_LABELS[m.accountStatus] ?? m.accountStatus}
            </span>
          )}
        </p>
      </Link>
      <RowMenu items={items} label={`More actions for ${display}`} disabled={pending} />

      <Modal
        open={confirming}
        title={isAdmin ? `Remove admin rights from ${display}?` : `Make ${display} an admin?`}
        tone={isAdmin ? "danger" : "neutral"}
        busy={pending}
        onClose={() => setConfirming(false)}
        description={
          isAdmin
            ? "They will no longer pass the admin check, and any dashboard login linked to this account stops working at its next request."
            : "They get the admin role on Help24. To open this console they also need a dashboard login linked to this account (Users > Admin roles)."
        }
        footer={
          <>
            <button type="button" className="btn-ghost" onClick={() => setConfirming(false)} disabled={pending}>
              Cancel
            </button>
            <button
              type="button"
              className={
                isAdmin
                  ? "inline-flex min-h-[44px] items-center justify-center rounded-lg bg-critical-500 px-4 text-sm font-semibold text-white hover:brightness-95 disabled:opacity-50"
                  : "btn-primary"
              }
              onClick={changeRole}
              disabled={pending}
            >
              {pending ? "Saving…" : isAdmin ? "Remove admin" : "Make admin"}
            </button>
          </>
        }
      >
        {error ? (
          <p role="alert" className="text-[13px] text-critical-700">
            {error}
          </p>
        ) : (
          <p className="text-[13px] text-gray-600">{m.email ?? m.id}</p>
        )}
      </Modal>
    </li>
  );
}
