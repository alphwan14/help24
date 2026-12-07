import "server-only";
import type { RecordAction, RecordItem, RecordMark, Tone } from "@/components/RecordList";
import { maskMediaUrl } from "@/lib/media-link";
import { fmtDay } from "@/lib/payment-items";
import { fmtPhone, telHref } from "@/lib/provider-matching";
import type { Person } from "@/lib/marketplace-people";

/**
 * Marketplace posts and providers as rows of the dashboard's list
 * (components/RecordList.tsx): the person's photo, what they posted, where,
 * the money, the state, and a ⋯ menu that can call them. Phone calls are how
 * the team finds someone for a request, so the number is on the row and
 * "Call" is in the menu.
 */

/** What the pages read about a post's author (an embed of users). */
export type Author = {
  name: string | null;
  email: string | null;
  phone_number?: string | null;
  avatar_url?: string | null;
  profile_image?: string | null;
} | null;

export const POST_STATUS: Record<string, { label: string; tone: Tone }> = {
  open: { label: "Open", tone: "info" },
  assigned: { label: "Assigned", tone: "brand" },
  completed: { label: "Completed", tone: "positive" },
  disputed: { label: "Disputed", tone: "critical" },
  cancelled: { label: "Cancelled", tone: "neutral" },
};

export function postStatus(status: string | null | undefined, archivedAt: string | null | undefined): RecordMark {
  if (archivedAt) return { label: "Archived", tone: "neutral", title: "Removed from the feed" };
  return POST_STATUS[status ?? ""] ?? { label: status ?? "Unknown", tone: "neutral" };
}

export function listingHref(postId: string): string {
  return `/dashboard/marketplace/requests/${encodeURIComponent(postId)}`;
}

function who(a: { name: string | null; email: string | null } | null | undefined, id: string | null | undefined): string {
  return a?.name?.trim() || a?.email || (id ? `${id.slice(0, 12)}…` : "Unknown");
}

export function authorPerson(a: Author | Person | undefined, id: string | null | undefined) {
  const photo = a && "photo" in a ? a.photo : (a as Author)?.avatar_url || (a as Author)?.profile_image || null;
  return { name: who(a, id), photo: maskMediaUrl(photo ?? null) };
}

/** Open the person, call them, copy their number and email. */
export function personActions(
  label: string,
  id: string | null | undefined,
  contact: { email?: string | null; phone?: string | null } | null | undefined,
): RecordAction[] {
  const phone = contact?.phone?.trim() || null;
  const tel = phone ? telHref(phone) : null;
  return [
    ...(id ? [{ label: `Open ${label}`, href: `/dashboard/users/${encodeURIComponent(id)}` }] : []),
    ...(tel && phone ? [{ label: `Call ${label} (${fmtPhone(phone)})`, href: tel }] : []),
    ...(phone ? [{ label: `Copy ${label}'s phone`, copy: phone, what: "Phone number" }] : []),
    ...(contact?.email ? [{ label: `Copy ${label}'s email`, copy: contact.email, what: "Email" }] : []),
  ];
}

export type PostBase = {
  id: string;
  title: string;
  category: string | null;
  location: string | null;
  status?: string | null;
  archived_at: string | null;
  author_user_id: string | null;
  created_at: string;
};

/**
 * A post row. [money] is the page's own wording of the price (budget, rate,
 * salary); [details] are the smart answers; [extraLine] anything else.
 */
export function postItem(
  r: PostBase,
  opts: {
    author: Author | Person | undefined;
    authorLabel: string;
    money?: string | null;
    details?: string[];
    marks?: RecordMark[];
    status?: RecordMark | null;
    tags?: string[];
    extraLines?: Array<Array<string | null | undefined | false>>;
    actions?: RecordAction[];
  },
): RecordItem {
  const a = opts.author;
  const phone = a && "phone" in a ? a.phone : (a as Author)?.phone_number ?? null;
  const href = listingHref(r.id);
  return {
    id: r.id,
    href,
    person: authorPerson(a, r.author_user_id),
    title: r.title?.trim() || "Untitled post",
    marks: opts.marks,
    lines: [
      [who(a, r.author_user_id), phone ? fmtPhone(phone) : null, r.category, r.location],
      ...(opts.details && opts.details.length ? [opts.details] : []),
      ...(opts.extraLines ?? []),
    ],
    aside: opts.money ?? null,
    asideSub: `Posted ${fmtDay(r.created_at)}`,
    status: opts.status === undefined ? postStatus(r.status, r.archived_at) : opts.status,
    faded: !!r.archived_at,
    tags: opts.tags,
    search: [r.author_user_id, a?.email, phone].filter(Boolean).join(" "),
    actions: [
      { label: "Open listing", href },
      ...(opts.actions ?? []),
      ...personActions(opts.authorLabel, r.author_user_id, { email: a?.email, phone }),
      { label: "Copy post ID", copy: r.id, what: "Post ID" },
    ],
  };
}
