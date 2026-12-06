import RestoringAccess from "../disputes/RestoringAccess";
import { ApiError, getCurrentAdmin, startEarly } from "@/lib/api";
import { maskMediaUrls } from "@/lib/media-link";
import { getSupportList, type ConversationStatus, type InboxFolder, type InboxLabel, type SupportList } from "@/lib/support";
import InboxView, { type InboxQuery } from "./InboxView";

// Members are waiting on these: never a cached render.
export const dynamic = "force-dynamic";

const STATUSES: ConversationStatus[] = ["open", "waiting", "closed"];
const LABELS: InboxLabel[] = ["support", "general", "security", "dataprotection"];

type PageProps = { searchParams: Promise<{ status?: string; label?: string; folder?: string; q?: string }> };

/**
 * The Inbox. Opens on everything (Inbox), newest activity first, like a
 * mailbox: an answered conversation stays in sight instead of seeming to
 * vanish. Folders, mailboxes and search only narrow the view; nothing here is
 * ever deleted (spam goes to Junk). The view itself is InboxView.
 */
export default async function InboxPage({ searchParams }: PageProps) {
  const params = await searchParams;
  const folder: InboxFolder | null = params.folder === "unread" || params.folder === "junk" ? params.folder : null;
  const query: InboxQuery = {
    folder,
    // A folder and a status are two ways to narrow the same list: one at a time.
    status: !folder && STATUSES.includes(params.status as ConversationStatus) ? (params.status as ConversationStatus) : null,
    label: LABELS.includes(params.label as InboxLabel) ? (params.label as InboxLabel) : null,
    q: (params.q ?? "").trim().slice(0, 100),
  };

  const listRequest = startEarly(
    getSupportList({
      status: query.status ?? undefined,
      label: query.label ?? undefined,
      folder: query.folder ?? undefined,
      q: query.q || undefined,
    }),
  );
  const admin = await getCurrentAdmin();
  if (!admin) return <RestoringAccess />;

  let list: SupportList | null = null;
  let failure: string | null = null;
  try {
    // Members' photos open under admin.help24.co.ke, never a storage address.
    list = maskMediaUrls(await listRequest);
  } catch (e) {
    failure = e instanceof ApiError ? e.message : "The Inbox could not be read.";
  }

  return <InboxView list={list} failure={failure} query={query} now={Date.now()} />;
}
