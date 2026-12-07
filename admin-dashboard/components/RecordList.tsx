"use client";

import Link from "next/link";
import { usePathname, useRouter, useSearchParams } from "next/navigation";
import { useMemo, useState } from "react";
import PersonAvatar from "@/components/PersonAvatar";
import RowMenu, { copyText, type RowMenuItem } from "@/components/RowMenu";

/**
 * The dashboard's list (owner's redesign, stage 3, 2026-12-07), the same shape
 * as the Inbox and Users: rows, not a spreadsheet.
 *
 *   top    a search box and, when the page has them, view chips with counts
 *   rows   the person's photo (initials when there is none), a title with
 *          small marks after it, one or two lines of detail, an aside on the
 *          right (an amount or a time), a status badge, and a ⋯ menu
 *
 * Pages build the rows on the server as plain data (strings, links, things to
 * copy), so one component draws every list the same way and nothing here
 * knows about payments or disputes. Filtering is in the browser: the page has
 * already loaded the rows, and search answers as you type. The view and the
 * search are kept in the address, so a filtered list can be shared.
 */

export type Tone = "positive" | "caution" | "critical" | "info" | "brand" | "neutral";

export type RecordMark = { label: string; tone?: Tone; title?: string };

export type RecordAction =
  | { label: string; href: string }
  | { label: string; copy: string; /** "Receipt number" → "Receipt number copied." */ what: string };

export type RecordItem = {
  id: string;
  /** Where the row opens. */
  href?: string | null;
  /** Whose row it is: photo, else initials. Leave out for rows without a person. */
  person?: { name: string; photo?: string | null } | null;
  title: string;
  /** Small coloured words after the title (Archived, Escalated, Top tier). */
  marks?: RecordMark[];
  /** Detail lines; each is its parts joined by " · ", empty parts dropped. */
  lines?: Array<Array<string | null | undefined | false>>;
  /** Top right: an amount or a time. */
  aside?: string | null;
  /** A time or a note reads quieter than an amount. */
  asideMuted?: boolean;
  /** Under the aside, smaller (a date under an amount). */
  asideSub?: string | null;
  status?: RecordMark | null;
  /** Greyed out (archived, closed). */
  faded?: boolean;
  /** Which views the row is in (see RecordView.id). */
  tags?: string[];
  /** Extra text search should find that is not shown (IDs, codes, phones). */
  search?: string;
  actions?: RecordAction[];
  /** A control drawn under the row's text (a button the page renders on the
   *  server, e.g. "Check with M-Pesa"). It sits above the row's link. */
  extra?: React.ReactNode;
};

export type RecordView = { id: string; label: string };

export const TONE_STYLES: Record<Tone, string> = {
  positive: "bg-positive-100 text-positive-700",
  caution: "bg-caution-100 text-caution-800",
  critical: "bg-critical-100 text-critical-700",
  info: "bg-info-100 text-info-700",
  brand: "bg-brand-100 text-brand-800",
  neutral: "bg-gray-100 text-gray-600",
};

const MARK_TEXT: Record<Tone, string> = {
  positive: "text-positive-700",
  caution: "text-caution-700",
  critical: "text-critical-700",
  info: "text-info-700",
  brand: "text-brand-700",
  neutral: "text-gray-500",
};

function line(parts: Array<string | null | undefined | false>): string {
  return parts.filter((p): p is string => typeof p === "string" && p.trim() !== "").join(" · ");
}

function haystack(r: RecordItem): string {
  return [r.title, r.id, r.search, r.person?.name, r.aside, r.status?.label, ...(r.marks ?? []).map((m) => m.label), ...(r.lines ?? []).map(line)]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();
}

function matches(hay: string, q: string): boolean {
  if (!q) return true;
  if (hay.includes(q.toLowerCase())) return true;
  // Phones and amounts are typed every way: 0712…, +254 712…, 12,500.
  const digits = q.replace(/\D/g, "");
  if (digits.length < 4) return false;
  const hayDigits = hay.replace(/[^\d\s]/g, "").replace(/\s+/g, " ");
  return hayDigits.replace(/\s/g, "").includes(digits) || hayDigits.includes(digits.replace(/^0/, ""));
}

export default function RecordList({
  items,
  views,
  allLabel = "All",
  noun,
  searchPlaceholder = "Search",
  emptyTitle,
  emptyHint,
  testId = "record-list",
  searchable = true,
}: {
  items: RecordItem[];
  views?: RecordView[];
  allLabel?: string;
  /** [singular, plural] for the count line: ["payment", "payments"]. */
  noun: [string, string];
  searchPlaceholder?: string;
  emptyTitle: string;
  emptyHint?: string;
  testId?: string;
  /** False when the page searches and pages on the server (Trust & Safety):
   *  then the list only draws the rows it is given. */
  searchable?: boolean;
}) {
  const router = useRouter();
  const pathname = usePathname();
  const params = useSearchParams();
  const viewParam = params.get("view");
  const view = views?.some((v) => v.id === viewParam) ? (viewParam as string) : "all";
  const [q, setQ] = useState(params.get("q") ?? "");
  const [notice, setNotice] = useState<string | null>(null);

  const setParam = (changes: Record<string, string | null>) => {
    const next = new URLSearchParams(params.toString());
    for (const [k, v] of Object.entries(changes)) {
      if (v) next.set(k, v);
      else next.delete(k);
    }
    const s = next.toString();
    router.replace(`${pathname}${s ? `?${s}` : ""}`, { scroll: false });
  };

  const indexed = useMemo(() => items.map((r) => ({ r, hay: haystack(r) })), [items]);

  const counts = useMemo(() => {
    const c = new Map<string, number>();
    for (const v of views ?? []) c.set(v.id, items.filter((r) => r.tags?.includes(v.id)).length);
    return c;
  }, [items, views]);

  const query = q.trim();
  const shown = useMemo(
    () => indexed.filter(({ r, hay }) => (view === "all" || r.tags?.includes(view)) && matches(hay, query)).map(({ r }) => r),
    [indexed, view, query],
  );

  const chip = "inline-flex h-8 shrink-0 items-center gap-2 rounded-lg px-3 text-[13px] whitespace-nowrap transition-colors";
  const off = `${chip} text-gray-600 hover:bg-surface hover:text-gray-900`;
  const on = `${chip} bg-surface font-semibold text-gray-900`;

  return (
    <section className="min-w-0 space-y-4" data-testid={testId}>
      {searchable && (
      <div className="flex flex-col gap-3 lg:flex-row lg:items-start lg:justify-between">
        {views && views.length > 0 ? (
          <nav aria-label="Views" className="-mx-1 flex min-w-0 gap-1 overflow-x-auto px-1 [scrollbar-width:none] lg:flex-wrap lg:overflow-visible [&::-webkit-scrollbar]:hidden">
            {[{ id: "all", label: allLabel }, ...views]
              .filter((v) => v.id === "all" || v.id === view || (counts.get(v.id) ?? 0) > 0)
              .map((v) => (
                <button
                  key={v.id}
                  type="button"
                  onClick={() => setParam({ view: v.id === "all" ? null : v.id })}
                  className={view === v.id ? on : off}
                  aria-current={view === v.id ? "page" : undefined}
                >
                  {v.label}
                  <span className={`tabular-nums text-[12px] ${view === v.id ? "text-gray-900" : "text-gray-400"}`}>
                    {v.id === "all" ? items.length : counts.get(v.id) ?? 0}
                  </span>
                </button>
              ))}
          </nav>
        ) : (
          <span />
        )}
        <div className="relative w-full lg:w-72 lg:shrink-0">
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
            placeholder={searchPlaceholder}
            aria-label={searchPlaceholder}
            className="input h-10 pl-9 text-[13.5px]"
            maxLength={100}
          />
        </div>
      </div>
      )}

      {(searchable || notice) && (
        <p className="text-[13px] text-gray-500" aria-live="polite">
          {searchable && (
            <>
              {shown.length} {shown.length === 1 ? noun[0] : noun[1]}
              {query ? ` matching "${query}"` : ""}
            </>
          )}
          {notice ? <span className={searchable ? "ml-3 text-gray-600" : "text-gray-600"}>{notice}</span> : null}
        </p>
      )}

      {shown.length === 0 ? (
        <div className="py-16 text-center">
          <p className="text-sm font-medium text-gray-700">{query ? `Nothing matches "${query}".` : emptyTitle}</p>
          {(query || emptyHint) && (
            <p className="mt-1 text-[13px] text-gray-400">{query ? "Try a name, an amount, a code or part of an ID." : emptyHint}</p>
          )}
        </div>
      ) : (
        <ul className="space-y-0.5" data-testid={`${testId}-rows`}>
          {shown.map((r) => (
            <RecordRow key={r.id} r={r} onNotice={setNotice} />
          ))}
        </ul>
      )}
    </section>
  );
}

function RecordRow({ r, onNotice }: { r: RecordItem; onNotice: (s: string) => void }) {
  const router = useRouter();
  const items: RowMenuItem[] = (r.actions ?? []).map((a) =>
    "href" in a
      ? {
          label: a.label,
          // A phone number or an address opens the phone or mail app, not a page.
          onSelect: () => (/^(tel|mailto):/.test(a.href) ? window.location.assign(a.href) : router.push(a.href)),
        }
      : {
          label: a.label,
          onSelect: () => void copyText(a.copy).then((ok) => onNotice(ok ? `${a.what} copied.` : "The browser did not allow copying.")),
        },
  );
  const lines = (r.lines ?? []).map(line).filter(Boolean);

  const body = (
    <>
      <div className="flex items-baseline gap-2">
        <p className="min-w-0 truncate text-sm font-medium text-gray-900">{r.title}</p>
        {/* Beside the title when there is room; on a phone, on a line of their own. */}
        {(r.marks ?? []).map((m) => (
          <span key={m.label} className={`hidden shrink-0 text-xs font-medium sm:inline ${MARK_TEXT[m.tone ?? "neutral"]}`} title={m.title}>
            {m.label}
          </span>
        ))}
        {r.aside && (
          <span className={`ml-auto shrink-0 pl-2 tabular-nums ${r.asideMuted ? "text-xs text-gray-400" : "text-sm font-medium text-gray-900"}`}>{r.aside}</span>
        )}
      </div>
      {(r.marks ?? []).length > 0 && (
        <p className="mt-0.5 flex flex-wrap gap-x-2 sm:hidden">
          {(r.marks ?? []).map((m) => (
            <span key={m.label} className={`text-xs font-medium ${MARK_TEXT[m.tone ?? "neutral"]}`}>
              {m.label}
            </span>
          ))}
        </p>
      )}
      {lines.map((l, i) => (
        <p key={i} className={`mt-0.5 break-words text-[13px] sm:truncate ${i === 0 ? "text-gray-500" : "text-gray-400"}`}>
          {l}
        </p>
      ))}
      {(r.status || r.asideSub) && (
        <p className="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1 text-[12.5px] text-gray-400">
          {r.status && (
            <span className={`badge ${TONE_STYLES[r.status.tone ?? "neutral"]}`} title={r.status.title}>
              {r.status.label}
            </span>
          )}
          {r.asideSub && <span className="whitespace-nowrap">{r.asideSub}</span>}
        </p>
      )}
    </>
  );

  return (
    <li className={`group relative flex items-start gap-3 rounded-xl px-2 py-3 transition-colors hover:bg-surface sm:px-3 ${r.faded ? "opacity-70" : ""}`}>
      {r.person && (
        <span className="mt-0.5 shrink-0">
          <PersonAvatar name={r.person.name} src={r.person.photo ?? null} size={40} />
        </span>
      )}
      <div className="min-w-0 flex-1">
        {r.href ? (
          <Link
            href={r.href}
            className="block focus:outline-none after:absolute after:inset-0 after:rounded-xl focus-visible:after:ring-2 focus-visible:after:ring-brand-500"
          >
            {body}
          </Link>
        ) : (
          body
        )}
        {r.extra ? <div className="relative z-10 mt-2">{r.extra}</div> : null}
      </div>
      {items.length > 0 ? <RowMenu items={items} label={`More actions for ${r.title}`} /> : <span className="w-8 shrink-0" aria-hidden />}
    </li>
  );
}
