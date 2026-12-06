"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useLayoutEffect, useRef, useState, useTransition } from "react";
import { createPortal } from "react-dom";
import { FilterLink, FilterResults, FilterScope } from "@/components/FilterTransition";
import PersonAvatar from "@/components/PersonAvatar";
import { agoLabel } from "@/lib/activity";
import { bulkSupport, markSupportRead, setSupportJunk, setSupportStatus } from "@/lib/support-actions";
import type {
  BulkAction,
  ConversationListItem,
  ConversationStatus,
  InboxFolder,
  InboxLabel,
  SupportList,
} from "@/lib/support";

/**
 * The Inbox (owner's redesign, 2026-12-07): a mailbox, not a list of names.
 *
 *   left   folders (Inbox, Unread, Needs reply, Waiting, Closed, Junk) and
 *          the mailboxes, each with its count; on a phone, rows of chips
 *   top    the folder's name and size, and search across who, what, the
 *          reference and every message
 *   rows   the sender's photo, unread in bold with a dot, a checkbox for the
 *          selection bar, and a ⋯ menu: Open, Reply, Mark as read/unread,
 *          Close/Reopen, Move to junk/Not junk, Copy link
 *
 * Unread is shared by the team (migration 150): opening a conversation reads
 * it for everyone. Nothing here deletes anything; spam goes to Junk.
 */

export type InboxQuery = {
  folder: InboxFolder | null;
  status: ConversationStatus | null;
  label: InboxLabel | null;
  q: string;
};

const STATUS_TEXT: Record<ConversationStatus, string> = {
  open: "Needs reply",
  waiting: "Waiting on member",
  closed: "Closed",
};

const MAILBOXES: Array<{ id: InboxLabel | null; name: string; apart?: boolean }> = [
  { id: null, name: "Every inbox" },
  { id: "support", name: "Support" },
  { id: "general", name: "General" },
  // Kept apart: security@ and dataprotection@ mail is never in "Every inbox".
  { id: "security", name: "Security", apart: true },
  { id: "dataprotection", name: "Data protection", apart: true },
];

export function inboxHref(q: Partial<InboxQuery>): string {
  const p = new URLSearchParams();
  if (q.folder) p.set("folder", q.folder);
  if (q.status) p.set("status", q.status);
  if (q.label) p.set("label", q.label);
  if (q.q) p.set("q", q.q);
  const s = p.toString();
  return `/dashboard/inbox${s ? `?${s}` : ""}`;
}

function folderTitle(q: InboxQuery): string {
  if (q.folder === "unread") return "Unread";
  if (q.folder === "junk") return "Junk";
  if (q.status) return STATUS_TEXT[q.status];
  return "Inbox";
}

export default function InboxView({
  list,
  failure,
  query,
  now,
}: {
  list: SupportList | null;
  failure: string | null;
  query: InboxQuery;
  now: number;
}) {
  const conversations = list?.conversations ?? [];
  const title = folderTitle(query);
  const scope = { label: query.label, q: query.q };

  return (
    <FilterScope>
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-[208px_minmax(0,1fr)]">
        <FolderPanel list={list} query={query} />

        <section className="min-w-0 space-y-4" aria-labelledby="inbox-title">
          <div className="flex flex-wrap items-end justify-between gap-3">
            <div className="min-w-0">
              <h2 id="inbox-title" className="text-[17px] font-semibold leading-tight text-gray-900">
                {title}
              </h2>
              <p className="mt-0.5 text-[13px] text-gray-500">
                {list ? countLine(conversations.length, list.unread ?? 0, query) : " "}
              </p>
            </div>
            <SearchBox query={query} />
          </div>

          {query.label === "security" || query.label === "dataprotection" ? (
            <p className="text-[13px]">
              <Link
                href={`/dashboard/inbox/new?from=${query.label}`}
                className="font-medium text-gray-900 hover:underline"
                data-testid={`${query.label}-new`}
              >
                New message from {query.label}@
              </Link>
            </p>
          ) : null}

          <FilterResults>
            {failure ? (
              <p role="alert" className="rounded-xl bg-critical-50 px-4 py-3 text-sm text-critical-700">
                {failure} Reload to try again.
              </p>
            ) : list && conversations.length === 0 ? (
              <EmptyState query={query} />
            ) : (
              <ConversationList conversations={conversations} query={query} now={now} key={inboxHref({ ...scope, folder: query.folder, status: query.status })} />
            )}
          </FilterResults>
        </section>
      </div>
    </FilterScope>
  );
}

function countLine(shown: number, unread: number, q: InboxQuery): string {
  const many = shown === 200 ? "200 most recent" : `${shown} ${shown === 1 ? "conversation" : "conversations"}`;
  if (q.q) return `${many} matching "${q.q}"`;
  if (q.folder === "junk") return `${many}. Spam is kept here, never deleted.`;
  return unread > 0 && q.folder !== "unread" ? `${many} · ${unread} unread` : many;
}

/* ── Folders and mailboxes ─────────────────────────────────────────────── */

function FolderPanel({ list, query }: { list: SupportList | null; query: InboxQuery }) {
  const base = { label: query.label, q: query.q };
  const folders: Array<{ key: string; name: string; href: string; active: boolean; count?: number; strong?: boolean }> = [
    { key: "all", name: "Inbox", href: inboxHref(base), active: !query.folder && !query.status, count: list?.unread, strong: true },
    { key: "unread", name: "Unread", href: inboxHref({ ...base, folder: "unread" }), active: query.folder === "unread", count: list?.unread, strong: true },
    { key: "open", name: "Needs reply", href: inboxHref({ ...base, status: "open" }), active: query.status === "open", count: list?.counts.open },
    { key: "waiting", name: "Waiting on member", href: inboxHref({ ...base, status: "waiting" }), active: query.status === "waiting", count: list?.counts.waiting },
    { key: "closed", name: "Closed", href: inboxHref({ ...base, status: "closed" }), active: query.status === "closed", count: list?.counts.closed },
    { key: "junk", name: "Junk", href: inboxHref({ ...base, folder: "junk" }), active: query.folder === "junk", count: list?.junk },
  ];
  const item = "flex items-center justify-between gap-3 rounded-lg px-3 h-9 text-[13.5px] transition-colors whitespace-nowrap";
  const off = `${item} text-gray-600 hover:bg-surface hover:text-gray-900`;
  const on = `${item} bg-surface font-semibold text-gray-900`;

  return (
    <nav aria-label="Inbox folders" className="min-w-0 space-y-5" data-testid="inbox-status-filters">
      <div className="-mx-1 flex gap-1 overflow-x-auto px-1 pb-1 lg:mx-0 lg:block lg:space-y-0.5 lg:overflow-visible lg:px-0 lg:pb-0 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
        {folders.map((f) => (
          <FilterLink key={f.key} href={f.href} active={f.active} className={off} activeClassName={on}>
            <span>{f.name}</span>
            {f.count != null && f.count > 0 && (
              <span className={`tabular-nums text-[12px] ${f.strong ? "font-semibold text-gray-900" : "text-gray-400"}`}>{f.count}</span>
            )}
          </FilterLink>
        ))}
      </div>

      <div>
        <p className="px-3 pb-1.5 text-[11px] font-medium text-gray-500">Mailboxes</p>
        <div className="-mx-1 flex gap-1 overflow-x-auto px-1 pb-1 lg:mx-0 lg:block lg:space-y-0.5 lg:overflow-visible lg:px-0 lg:pb-0 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
          {MAILBOXES.map((m) => {
            const unread = m.id ? list?.unread_by_label?.[m.id] ?? 0 : 0;
            const open = m.id ? list?.open_by_label?.[m.id] ?? 0 : 0;
            return (
              <FilterLink
                key={m.id ?? "all"}
                href={inboxHref({ folder: query.folder, status: query.status, q: query.q, label: m.id })}
                active={query.label === m.id}
                className={`${off} ${m.apart ? "lg:mt-2" : ""}`}
                activeClassName={`${on} ${m.apart ? "lg:mt-2" : ""}`}
              >
                <span>{m.name}</span>
                {/* Security and Data protection count what needs an answer;
                    the everyday mailboxes count what nobody has opened. */}
                {m.apart ? (
                  open > 0 && (
                    <span className="tabular-nums text-[12px] font-medium text-caution-700" data-testid={`${m.id}-open`}>
                      {open}
                    </span>
                  )
                ) : unread > 0 ? (
                  <span className="tabular-nums text-[12px] font-semibold text-gray-900">{unread}</span>
                ) : null}
              </FilterLink>
            );
          })}
        </div>
      </div>
    </nav>
  );
}

/* ── Search ────────────────────────────────────────────────────────────── */

function SearchBox({ query }: { query: InboxQuery }) {
  const router = useRouter();
  const [text, setText] = useState(query.q);
  const [pending, startTransition] = useTransition();
  useEffect(() => setText(query.q), [query.q]);
  const go = (q: string) => startTransition(() => router.push(inboxHref({ ...query, q: q.trim() })));

  return (
    <form
      role="search"
      className="relative w-full sm:w-72"
      onSubmit={(e) => {
        e.preventDefault();
        go(text);
      }}
    >
      <SearchIcon className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-gray-400" />
      <input
        type="search"
        value={text}
        onChange={(e) => {
          setText(e.target.value);
          // Clearing the box shows everything again without another Enter.
          if (!e.target.value && query.q) go("");
        }}
        placeholder="Search name, email, subject, message"
        aria-label="Search the Inbox"
        className="input h-10 pl-9 pr-8 text-[13.5px]"
        maxLength={100}
      />
      {pending && <span className="absolute right-3 top-1/2 h-1.5 w-1.5 -translate-y-1/2 animate-pulse rounded-full bg-gray-400" aria-hidden="true" />}
    </form>
  );
}

/* ── The list ──────────────────────────────────────────────────────────── */

function ConversationList({ conversations, query, now }: { conversations: ConversationListItem[]; query: InboxQuery; now: number }) {
  const router = useRouter();
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [pending, startTransition] = useTransition();
  const [message, setMessage] = useState<string | null>(null);
  const inJunk = query.folder === "junk";
  const allOn = selected.size > 0 && selected.size === conversations.length;

  const toggle = (id: string) =>
    setSelected((s) => {
      const n = new Set(s);
      if (n.has(id)) n.delete(id);
      else n.add(id);
      return n;
    });

  const runBulk = (action: BulkAction) => {
    const ids = [...selected];
    setMessage(null);
    startTransition(async () => {
      const r = await bulkSupport(ids, action);
      if (!r.ok) {
        setMessage(r.error ?? "That did not work. Please try again.");
        return;
      }
      setSelected(new Set());
      router.refresh();
    });
  };

  return (
    <div className="space-y-2">
      <div className="hidden min-h-10 flex-wrap items-center gap-x-4 gap-y-2 px-2 text-[13px] sm:flex" data-testid="inbox-bulk-bar">
        <label className="flex items-center gap-2 text-gray-500">
          <input
            type="checkbox"
            className="h-4 w-4 rounded border-gray-300 accent-gray-900"
            checked={allOn}
            onChange={() => setSelected(allOn ? new Set() : new Set(conversations.map((c) => c.id)))}
            aria-label="Select every conversation shown"
          />
          {selected.size > 0 ? <span className="font-medium text-gray-900">{selected.size} selected</span> : <span>Select</span>}
        </label>
        {selected.size > 0 && (
          <div className="flex flex-wrap items-center gap-x-4 gap-y-1">
            <BulkButton onClick={() => runBulk("read")} disabled={pending}>Mark as read</BulkButton>
            <BulkButton onClick={() => runBulk("unread")} disabled={pending}>Mark as unread</BulkButton>
            <BulkButton onClick={() => runBulk("close")} disabled={pending}>Close</BulkButton>
            {inJunk ? (
              <BulkButton onClick={() => runBulk("unjunk")} disabled={pending}>Not junk</BulkButton>
            ) : (
              <BulkButton onClick={() => runBulk("junk")} disabled={pending}>Move to junk</BulkButton>
            )}
            <button type="button" className="text-gray-400 hover:text-gray-700" onClick={() => setSelected(new Set())}>
              Clear
            </button>
          </div>
        )}
        {message && (
          <p role="alert" className="text-critical-700">
            {message}
          </p>
        )}
      </div>

      <ul className={`space-y-0.5 transition-opacity ${pending ? "opacity-60" : ""}`} data-testid="inbox-list">
        {conversations.map((c) => (
          <Row key={c.id} c={c} now={now} checked={selected.has(c.id)} onCheck={() => toggle(c.id)} inJunk={inJunk} />
        ))}
      </ul>
    </div>
  );
}

function BulkButton({ children, onClick, disabled }: { children: React.ReactNode; onClick: () => void; disabled?: boolean }) {
  return (
    <button type="button" onClick={onClick} disabled={disabled} className="font-medium text-gray-700 hover:text-gray-900 disabled:opacity-50">
      {children}
    </button>
  );
}

function Row({
  c,
  now,
  checked,
  onCheck,
  inJunk,
}: {
  c: ConversationListItem;
  now: number;
  checked: boolean;
  onCheck: () => void;
  inJunk: boolean;
}) {
  const who = c.contact_name || c.contact_email || "Help24 member";
  const unread = !!c.unread;
  const needsReply = c.status === "open";
  const href = `/dashboard/inbox/${c.id}`;

  return (
    <li
      className={`group relative flex items-start gap-3 rounded-xl px-2 py-3 transition-colors hover:bg-surface sm:px-3 ${checked ? "bg-surface" : ""}`}
      data-unread={unread || undefined}
    >
      <input
        type="checkbox"
        checked={checked}
        onChange={onCheck}
        aria-label={`Select the conversation with ${who}`}
        className="relative z-10 mt-2.5 hidden h-4 w-4 shrink-0 rounded border-gray-300 accent-gray-900 sm:block"
      />
      <PersonAvatar name={who} src={c.photo_url} size={40} className="mt-0.5" />
      <Link href={href} className="min-w-0 flex-1 focus:outline-none after:absolute after:inset-0 after:rounded-xl focus-visible:after:ring-2 focus-visible:after:ring-brand-500">
        <div className="flex items-baseline gap-2">
          <p className={`min-w-0 truncate text-sm ${unread ? "font-semibold text-gray-900" : "text-gray-700"}`}>
            {unread && <span className="mr-2 inline-block h-2 w-2 rounded-full bg-accent-500 align-middle" aria-label="Unread" />}
            {who}
            {c.label === "general" && <span className="ml-2 text-xs font-normal text-gray-400">General</span>}
            {c.reply_via === "app" && (
              <span className="ml-2 text-xs font-normal text-gray-400" data-testid="row-app">
                App
              </span>
            )}
          </p>
          <span className="ml-auto flex shrink-0 items-center gap-1.5 text-xs text-gray-400">
            {/* On a phone the name and subject need the room; the folder says the status. */}
            <span className={`hidden sm:inline ${needsReply ? "font-medium text-caution-700" : "text-gray-500"}`} data-testid="row-status">
              {STATUS_TEXT[c.status]}
            </span>
            <span className="hidden sm:inline" aria-hidden="true">·</span>
            <span className={unread ? "font-semibold text-gray-900" : ""}>{agoLabel(Date.parse(c.last_message_at), now)}</span>
          </span>
        </div>
        <p className={`mt-0.5 truncate text-[13.5px] ${unread ? "font-semibold text-gray-900" : "text-gray-700"}`}>
          {c.subject}
          <span className="ml-2 text-xs font-normal text-gray-400">{c.ref}</span>
        </p>
        {c.preview && (
          <p className="mt-0.5 truncate text-[13px] text-gray-500">
            {c.preview.author === "staff" ? "You: " : ""}
            {c.preview.body}
          </p>
        )}
      </Link>
      <RowMenu c={c} inJunk={inJunk} />
    </li>
  );
}

/* ── The ⋯ menu ────────────────────────────────────────────────────────── */

function RowMenu({ c, inJunk }: { c: ConversationListItem; inJunk: boolean }) {
  const router = useRouter();
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<{ top: number; left: number } | null>(null);
  const [copied, setCopied] = useState(false);
  const [pending, startTransition] = useTransition();
  const button = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const href = `/dashboard/inbox/${c.id}`;
  const WIDTH = 208;

  // Drawn in a portal, fixed to the screen: inside the list it would be cut
  // off by <main>'s scroll box on the last rows (as the period picker was).
  useLayoutEffect(() => {
    if (!open) return;
    const r = button.current?.getBoundingClientRect();
    if (!r) return;
    const height = 6 * 36 + 12;
    const below = r.bottom + 4 + height < window.innerHeight;
    setPos({
      top: below ? r.bottom + 4 : Math.max(8, r.top - 4 - height),
      left: Math.min(Math.max(8, r.right - WIDTH), window.innerWidth - WIDTH - 8),
    });
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const close = () => setOpen(false);
    const onDown = (e: PointerEvent) => {
      const t = e.target as Node;
      if (!menu.current?.contains(t) && !button.current?.contains(t)) close();
    };
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && close();
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    document.addEventListener("scroll", close, true);
    window.addEventListener("resize", close);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
      document.removeEventListener("scroll", close, true);
      window.removeEventListener("resize", close);
    };
  }, [open]);

  const act = (job: () => Promise<{ ok: boolean }>) => {
    setOpen(false);
    startTransition(async () => {
      await job();
      router.refresh();
    });
  };

  const items: Array<{ label: string; onSelect: () => void }> = [
    { label: "Open", onSelect: () => (setOpen(false), router.push(href)) },
    { label: "Reply", onSelect: () => (setOpen(false), router.push(`${href}#reply`)) },
    c.unread
      ? { label: "Mark as read", onSelect: () => act(() => markSupportRead(c.id, true)) }
      : { label: "Mark as unread", onSelect: () => act(() => markSupportRead(c.id, false)) },
    c.status === "closed"
      ? { label: "Reopen", onSelect: () => act(() => setSupportStatus(c.id, "open")) }
      : { label: "Close", onSelect: () => act(() => setSupportStatus(c.id, "closed")) },
    inJunk || c.junk_at
      ? { label: "Not junk", onSelect: () => act(() => setSupportJunk(c.id, false)) }
      : { label: "Move to junk", onSelect: () => act(() => setSupportJunk(c.id, true)) },
    {
      label: copied ? "Link copied" : "Copy link",
      onSelect: () => {
        void navigator.clipboard?.writeText(`${window.location.origin}${href}`).then(() => {
          setCopied(true);
          setTimeout(() => {
            setCopied(false);
            setOpen(false);
          }, 900);
        });
      },
    },
  ];

  return (
    <>
      <button
        ref={button}
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={`More actions for ${c.subject}`}
        onClick={() => setOpen((o) => !o)}
        disabled={pending}
        className={`relative z-10 -mr-1 flex h-9 w-9 shrink-0 items-center justify-center rounded-lg text-gray-400 transition-colors hover:bg-gray-200/60 hover:text-gray-900 ${open ? "bg-gray-200/60 text-gray-900" : ""}`}
      >
        <DotsIcon className="h-[18px] w-[18px]" />
      </button>
      {open &&
        pos &&
        createPortal(
          <div
            ref={menu}
            role="menu"
            aria-label={`Actions for ${c.subject}`}
            className="fixed z-[70] rounded-xl border border-gray-200 bg-surface p-1.5 shadow-lg"
            style={{ top: pos.top, left: pos.left, width: WIDTH }}
          >
            {items.map((it) => (
              <button
                key={it.label}
                type="button"
                role="menuitem"
                onClick={it.onSelect}
                className="flex h-9 w-full items-center rounded-lg px-3 text-left text-[13.5px] text-gray-700 hover:bg-gray-100 hover:text-gray-900"
              >
                {it.label}
              </button>
            ))}
          </div>,
          document.body,
        )}
    </>
  );
}

/* ── Empty states ──────────────────────────────────────────────────────── */

function EmptyState({ query }: { query: InboxQuery }) {
  const [head, sub] = query.q
    ? [`Nothing matches "${query.q}".`, "Try a name, an email address, a reference like H24-ABC234, or words from a message."]
    : query.folder === "unread"
      ? ["You're all caught up.", "New mail and app messages appear here until someone opens them."]
      : query.folder === "junk"
        ? ["No junk.", "Conversations moved to junk wait here, out of every other list, until you restore them."]
        : query.status === "open"
          ? ["Nothing needs a reply.", "Conversations land here when a member writes and nobody has answered yet."]
          : query.label === "security"
            ? ["No conversations here.", "New mail to security@ appears here as it arrives."]
            : query.label === "dataprotection"
              ? ["No conversations here.", "New mail to dataprotection@ appears here as it arrives."]
              : ["No conversations here.", "New mail to support@ and info@, and messages from the app, appear here as they arrive."];
  return (
    <div className="py-16 text-center">
      <p className="text-sm font-medium text-gray-700">{head}</p>
      <p className="mt-1 text-[13px] text-gray-400">{sub}</p>
    </div>
  );
}

function SearchIcon({ className }: { className?: string }) {
  return (
    <svg className={className} fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2} aria-hidden>
      <path strokeLinecap="round" strokeLinejoin="round" d="M21 21l-4.35-4.35M10.5 18a7.5 7.5 0 100-15 7.5 7.5 0 000 15z" />
    </svg>
  );
}

function DotsIcon({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" fill="currentColor" aria-hidden>
      <circle cx="5" cy="12" r="1.8" />
      <circle cx="12" cy="12" r="1.8" />
      <circle cx="19" cy="12" r="1.8" />
    </svg>
  );
}
