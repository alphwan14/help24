// The backend's support Inbox (/admin/support, migration 138) for the e2e
// run: conversations and messages in memory, with the same outcomes as the
// real service (backend/src/support/support.service.ts): a sent reply waits on
// the member, a failed one stays on Help24 and can be sent again, a note is
// never emailed.
import { randomUUID } from "node:crypto";

/** Who answers each inbox, as the backend's identityFor (support-rules.ts). */
const IDENTITIES = {
  support: { address: "support@help24.co.ke", signature: "Help24 Support" },
  general: { address: "support@help24.co.ke", signature: "Help24 Support" },
  security: { address: "security@help24.co.ke", signature: "Help24 Security" },
  dataprotection: { address: "dataprotection@help24.co.ke", signature: "Help24 Data Protection" },
};
/** Inboxes listed only on their own, never in "Every inbox". */
const SEPARATE = ["security", "dataprotection"];

export function createFakeSupport({ personByEmail }) {
  const conversations = [];
  const messages = [];
  /** Every email the Inbox sent, as the mail provider would have. */
  const mailOut = [];
  /** Every in-app answer's notification, as NotificationsService would have sent it. */
  const pushOut = [];
  let mailDown = false;
  let refSeq = 0;

  const now = () => new Date().toISOString();
  const touch = (c, status) => {
    if (status) c.status = status;
    c.last_message_at = now();
  };
  const open = ({ email, name = null, subject, startedBy, label = "support", replyVia = "email" }) => {
    const c = {
      id: randomUUID(),
      ref: `H24-TEST${String.fromCharCode(65 + (refSeq++ % 26))}${String.fromCharCode(65 + (refSeq % 26))}`,
      label, status: "open", subject, contact_email: email.toLowerCase(), contact_name: name,
      user_id: personByEmail(email)?.id ?? null, started_by: startedBy, reply_via: replyVia, member_read_at: null,
      last_message_at: now(), created_at: now(),
      // Migration 150: an admin's own thread starts read; a member's starts unread.
      staff_read_at: startedBy === "staff" ? now() : null, last_member_message_at: startedBy === "member" ? now() : null, junk_at: null,
    };
    conversations.push(c);
    return c;
  };
  const deliver = (c, m) => {
    if (mailDown) {
      m.delivery = "failed";
      m.delivery_error = "Email sending is not set up on the server (RESEND_API_KEY).";
      touch(c, "open");
    } else {
      m.delivery = "sent";
      m.delivery_error = null;
      const who = IDENTITIES[c.label] ?? IDENTITIES.support;
      mailOut.push({
        from: `${who.signature} <${who.address}>`,
        to: c.contact_email,
        subject: `Re: ${c.subject} [${c.ref}]`,
        text: `${m.body}\n\n${who.signature}\nhelp24.co.ke`,
      });
      touch(c, "waiting");
    }
    return { id: m.id, delivery: m.delivery, delivery_error: m.delivery_error };
  };
  const reply = (c, admin, body) => {
    const inApp = c.reply_via === "app";
    const m = { id: randomUUID(), conversation_id: c.id, author: "staff", admin_id: admin.id, internal: false, channel: inApp ? "app" : "email", body: body.trim(), full_body: null, sender_verified: null, attachment_count: 0, delivery: "sending", delivery_error: null, created_at: now() };
    messages.push(m);
    if (!inApp) return deliver(c, m);
    // An in-app thread: stored is delivered, then a notification to the member.
    m.delivery = "sent";
    pushOut.push({ userId: c.user_id, type: "support_reply", title: "Help24 Support", body: m.body.slice(0, 140) });
    touch(c, "waiting");
    return { id: m.id, delivery: "sent", delivery_error: null };
  };

  /** The backend's generated column (migration 150). */
  const unreadOf = (c) => !c.staff_read_at || (!!c.last_member_message_at && c.last_member_message_at > c.staff_read_at);
  const applyAction = (c, action, admin) => {
    if (action === "read") c.staff_read_at = now();
    if (action === "unread") c.staff_read_at = null;
    if (action === "junk") (c.junk_at = now()), (c.junk_by = admin.id);
    if (action === "unjunk") (c.junk_at = null), (c.junk_by = null);
    if (action === "close") c.status = "closed";
    if (action === "reopen") c.status = "open";
  };

  return {
    mailOut,
    pushOut,
    conversations,
    /** As if the member had written from the app (Message Help24, POST /support/app/messages). */
    fromApp({ email, name = null, text, readAt = null, photos = [] }) {
      const c = open({ email, name, subject: (text.split("\n")[0] || "Photo").slice(0, 80), startedBy: "member", replyVia: "app" });
      c.member_read_at = readAt;
      const attachments = photos.map((url) => ({ url, mime: "image/svg+xml" }));
      messages.push({ id: randomUUID(), conversation_id: c.id, author: "member", admin_id: null, internal: false, channel: "app", body: text, full_body: null, sender_verified: true, attachment_count: attachments.length, attachments, delivery: null, delivery_error: null, created_at: now() });
      return c;
    },
    setMailDown(v) {
      mailDown = v;
    },
    /** As if workers/help24-mail had delivered an email to one of our addresses. */
    inbound({ from, name = null, to = "support@help24.co.ke", subject, text, verified = true, attachments = 0 }) {
      const label = to.startsWith("security@")
        ? "security"
        : to.startsWith("dataprotection@")
          ? "dataprotection"
          : to.startsWith("info@")
            ? "general"
            : "support";
      const c = open({ email: from, name, subject, startedBy: "member", label });
      messages.push({ id: randomUUID(), conversation_id: c.id, author: "member", admin_id: null, internal: false, channel: "email", body: text, full_body: null, sender_verified: verified, attachment_count: attachments, delivery: null, delivery_error: null, created_at: now() });
      c.last_member_message_at = now();
      return c;
    },
    /** Handles /admin/support/*; `admin` is the token's admin. Returns the response, or null if not ours. */
    handle({ method, p, url, body, admin, send, apiFail }) {
      if (method === "GET" && p === "/admin/support/conversations") {
        const status = url.searchParams.get("status");
        const label = url.searchParams.get("label");
        const folder = url.searchParams.get("folder");
        const q = (url.searchParams.get("q") ?? "").trim().toLowerCase();
        // Without a label: support@ and info@ only; security@ and dataprotection@ are listed on their own.
        const inScope = (c) => (label ? c.label === label : !SEPARATE.includes(c.label));
        const matches = (c) =>
          !q || q.length < 2 ||
          [c.subject, c.contact_name, c.contact_email, c.ref].some((v) => (v ?? "").toLowerCase().includes(q)) ||
          messages.some((m) => m.conversation_id === c.id && m.body.toLowerCase().includes(q));
        const list = conversations
          .filter((c) => (folder === "junk" ? c.junk_at : !c.junk_at))
          .filter((c) => (folder === "unread" ? unreadOf(c) : true))
          .filter((c) => (status ? c.status === status : true) && inScope(c) && matches(c))
          .sort((a, b) => b.last_message_at.localeCompare(a.last_message_at))
          .map((c) => {
            const last = messages.filter((m) => m.conversation_id === c.id && !m.internal).at(-1);
            return { ...c, unread: unreadOf(c), preview: last ? { author: last.author, body: last.body.slice(0, 160) } : null, photo_url: personByEmail(c.contact_email)?.photo ?? null };
          });
        const live = conversations.filter((c) => !c.junk_at);
        const counts = { open: 0, waiting: 0, closed: 0 };
        for (const c of live.filter(inScope)) counts[c.status]++;
        const open_by_label = { support: 0, general: 0, security: 0, dataprotection: 0 };
        const unread_by_label = { support: 0, general: 0, security: 0, dataprotection: 0 };
        for (const c of live) {
          if (c.status === "open") open_by_label[c.label]++;
          if (unreadOf(c)) unread_by_label[c.label]++;
        }
        const unread = live.filter((c) => inScope(c) && unreadOf(c)).length;
        const junk = conversations.filter((c) => inScope(c) && c.junk_at).length;
        return send(200, { counts, unread, junk, open_by_label, unread_by_label, conversations: list });
      }
      if (method === "POST" && p === "/admin/support/conversations/bulk") {
        const ids = [...new Set(body.ids ?? [])];
        for (const c of conversations.filter((x) => ids.includes(x.id))) applyAction(c, body.action, admin);
        return send(200, { action: body.action, updated: ids.length });
      }
      if (method === "POST" && p === "/admin/support/conversations") {
        if (!body.email || !body.subject?.trim() || !body.body?.trim()) return apiFail(400, "Write a message first.");
        const senders = ["support", "security", "dataprotection"];
        if (body.from !== undefined && !senders.includes(body.from)) return apiFail(400, `from must be one of: ${senders.join(", ")}`);
        const c = open({ email: body.email, subject: body.subject.trim(), startedBy: "staff", label: body.from ?? "support" });
        return send(201, { conversationId: c.id, ...reply(c, admin, body.body) });
      }
      const m = /^\/admin\/support\/conversations\/([0-9a-f-]{36})(\/.*)?$/.exec(p);
      if (!m) return null;
      const c = conversations.find((x) => x.id === m[1]);
      if (!c) return apiFail(404, "Conversation not found.");
      const rest = m[2] ?? "";
      if (method === "POST" && rest === "/read") {
        applyAction(c, body.read ? "read" : "unread", admin);
        return send(200, { id: c.id, unread: unreadOf(c) });
      }
      if (method === "POST" && rest === "/junk") {
        applyAction(c, body.junk ? "junk" : "unjunk", admin);
        return send(200, { id: c.id, junk: !!c.junk_at });
      }
      if (method === "GET" && rest === "") {
        const person = c.user_id ? personByEmail(c.contact_email) : null;
        return send(200, {
          conversation: { ...c, unread: unreadOf(c) },
          member: person ? { id: person.id, name: null, email: person.email, phone_number: null, created_at: "2026-09-01T08:00:00Z", last_seen: null, photo_url: person.photo ?? null } : null,
          messages: messages.filter((x) => x.conversation_id === c.id).map((x) => ({ ...x, admin_name: x.admin_id ? admin.name : null })),
        });
      }
      if (method === "PATCH" && rest === "") {
        if (!["open", "waiting", "closed"].includes(body.status)) return apiFail(400, "Unknown status.");
        c.status = body.status;
        return send(200, { id: c.id, status: c.status });
      }
      if (method === "POST" && rest === "/replies") {
        if (!body.body?.trim()) return apiFail(400, "Write a message first.");
        return send(201, reply(c, admin, body.body));
      }
      if (method === "POST" && rest === "/notes") {
        if (!body.body?.trim()) return apiFail(400, "Write a message first.");
        const note = { id: randomUUID(), conversation_id: c.id, author: "staff", admin_id: admin.id, internal: true, channel: "note", body: body.body.trim(), full_body: null, sender_verified: null, attachment_count: 0, delivery: null, delivery_error: null, created_at: now() };
        messages.push(note);
        return send(201, { id: note.id });
      }
      const retry = /^\/messages\/([0-9a-f-]{36})\/retry$/.exec(rest);
      if (method === "POST" && retry) {
        const msg = messages.find((x) => x.id === retry[1] && x.conversation_id === c.id);
        if (!msg || msg.delivery !== "failed") return apiFail(400, "Only a reply that was not sent can be sent again.");
        return send(200, deliver(c, msg));
      }
      return null;
    },
  };
}
