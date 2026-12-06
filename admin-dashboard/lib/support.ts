import "server-only";
import { adminRequest } from "./api";

/**
 * The support Inbox (backend /admin/support, migration 138): mail to
 * support@ and info@ as conversations, answered by email as "Help24 Support".
 */

export type ConversationStatus = "open" | "waiting" | "closed";
export type InboxLabel = "support" | "general" | "security" | "dataprotection";

export type Conversation = {
  id: string;
  ref: string;
  label: InboxLabel;
  status: ConversationStatus;
  subject: string;
  /** Empty only for an app thread whose member has no email. */
  contact_email: string | null;
  contact_name: string | null;
  user_id: string | null;
  started_by: "member" | "staff";
  /** Where answers go: by email, or into the Help24 app (Message Help24, migration 142). */
  reply_via: "email" | "app";
  /** When the member last opened their thread in the app. */
  member_read_at: string | null;
  last_message_at: string;
  created_at: string;
  /** Migration 150, shared by the team: never opened, or the member wrote since. */
  unread?: boolean;
  /** In the Junk folder since; out of every other list. */
  junk_at?: string | null;
};

/** What the Inbox can be narrowed to besides a status (migration 150). */
export type InboxFolder = "unread" | "junk";

/** One action on several conversations (the Inbox's selection bar). */
export type BulkAction = "read" | "unread" | "junk" | "unjunk" | "close" | "reopen";

export type ConversationListItem = Conversation & {
  preview: { author: "member" | "staff"; body: string } | null;
  /** The member's profile photo, when the sender has a Help24 account. */
  photo_url?: string | null;
};

export type SupportList = {
  counts: Record<ConversationStatus, number>;
  /** Unread and Junk, in the same scope as counts (migration 150). */
  unread?: number;
  junk?: number;
  /** Conversations needing a reply, per inbox (absent from an older backend). */
  open_by_label?: Record<InboxLabel, number>;
  unread_by_label?: Record<InboxLabel, number>;
  conversations: ConversationListItem[];
};

export type SupportMessage = {
  id: string;
  author: "member" | "staff";
  admin_id: string | null;
  admin_name: string | null;
  internal: boolean;
  channel: "email" | "app" | "note";
  body: string;
  full_body: string | null;
  sender_verified: boolean | null;
  attachment_count: number;
  /** Photos sent from the app (migration 143), as short-lived signed links. */
  attachments?: Array<{ url: string; mime: string }>;
  delivery: "sending" | "sent" | "failed" | null;
  delivery_error: string | null;
  created_at: string;
};

export type SupportMember = {
  id: string;
  name: string | null;
  email: string | null;
  phone_number: string | null;
  created_at: string | null;
  last_seen: string | null;
  photo_url?: string | null;
};

export type SupportThread = {
  conversation: Conversation;
  member: SupportMember | null;
  messages: SupportMessage[];
};

export const STATUS_LABELS: Record<ConversationStatus, string> = {
  open: "Needs reply",
  waiting: "Waiting on member",
  closed: "Closed",
};

export function getSupportList(filter: {
  status?: ConversationStatus;
  label?: InboxLabel;
  folder?: InboxFolder;
  q?: string;
}): Promise<SupportList> {
  const q = new URLSearchParams();
  if (filter.status) q.set("status", filter.status);
  if (filter.label) q.set("label", filter.label);
  if (filter.folder) q.set("folder", filter.folder);
  if (filter.q) q.set("q", filter.q);
  const qs = q.toString();
  return adminRequest<SupportList>(`/admin/support/conversations${qs ? `?${qs}` : ""}`);
}

export function getSupportThread(id: string): Promise<SupportThread> {
  return adminRequest<SupportThread>(`/admin/support/conversations/${encodeURIComponent(id)}`);
}
