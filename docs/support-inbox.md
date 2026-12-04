# Support Inbox — members and Help24, both ways

Status: **phase 1 LIVE (2026-11-10).** Backend, dashboard and Worker deployed;
support@, info@ and security@ route to the Worker; DMARC `p=none`; copies go to
the owner's two inboxes (FORWARD_TO is a list); round trip tested from Yahoo and
Gmail. security@ is its own inbox since 2026-11-11 (migration 140): listed only
under Security, answered from security@ as "Help24 Security". dataprotection@
gets the same treatment (migration 147, built 2026-12-04, NOT live yet: see
"dataprotection@" below). Admins are told
about waiting mail by email: see [admin-alert-emails.md](admin-alert-emails.md).
Owner decisions 2026-11-10:
build the Inbox with email first; replies are signed "Help24 Support"; info@
lands in the same Inbox labelled General; keep a copy of every email going to
the team's existing inbox for the first weeks; the new backend work is approved.

## What it is

One place in the dashboard, **Inbox** (under Queues), where every conversation
between a member and Help24 lives, whatever channel it came in on.

| Address | Purpose | Lands in |
|---|---|---|
| `support@help24.co.ke` | Help, problems, account questions; the address the app and website already show | Inbox, **Support** |
| `info@help24.co.ke` | General enquiries | Inbox, **General** |
| `security@help24.co.ke` | Sender of auth emails (Supabase); replies to them and security reports | Inbox, **Security** (its own view, never in "Every inbox") |
| `dataprotection@help24.co.ke` | Kenya Data Protection Act requests: access, correction, deletion (asked for by the company's advocate) | Inbox, **Data protection** (its own view, never in "Every inbox") |

Members always see **"Help24 Support"** (security@ mail: **"Help24 Security"**; dataprotection@ mail: **"Help24 Data Protection"**).
When several of our addresses are on one email, the first match wins: security@,
then dataprotection@, then support@, then info@. Which admin wrote a reply is recorded
for the team only. Internal notes are never sent.

## How mail flows

```
member's email
  → Cloudflare Email Routing (support@, info@)
  → Email Worker workers/help24-mail
        ├─ copy to FORWARD_TO (team inbox, safety net)
        └─ POST /support/inbound-email, HMAC-signed
  → backend SupportService → support_conversations / support_messages (138)
  → dashboard Inbox (/dashboard/inbox), alert "support conversations waiting"

staff reply in the Inbox
  → backend → Resend, from "Help24 Support <support@help24.co.ke>",
    subject "Re: <subject> [H24-XXXXXX]", threaded with Message-ID headers
  → member's mailbox; their reply comes back the same way into the same thread
```

**Threading.** A reply finds its conversation by, in order: the `[H24-…]`
reference in its subject from the same sender; the In-Reply-To/References
headers against messages we hold, from the same sender; or the same sender's
open thread on the same subject within 14 days. Otherwise it starts a new one.

**Safety.**
- The inbound endpoint is public only at the door; every request must carry the
  Worker's HMAC signature (five-minute window). Mis-signed requests get 401.
- An email's From line can be forged. The Inbox shows "Sender not verified"
  when the receiving server's SPF/DKIM/DMARC verdict did not vouch for it, and
  linking an address to a member is for display only: nothing is granted
  because of it. The Inbox reminds staff to confirm identity before changing
  an account.
- Auto-replies, bounces, mailing lists and mail from our own domain are never
  stored, so replies cannot loop.
- The same email delivered twice is stored once (unique Message-ID).
- A reply that cannot be sent is kept, marked **Not sent** with the reason, and
  sent again with **Try again** (same idempotency key: never delivered twice).
- Nothing is lost silently: if the backend cannot take an email and no copy
  went to the team inbox, the Worker refuses it, so the sender is told.

## What exists after phase 1

| Piece | Where |
|---|---|
| Tables, RLS (service role only) | `supabase/migrations/138_support_inbox.sql` |
| Rules (threading, quoting, signature, reply email) | `backend/src/support/support-rules.ts` |
| Inbox service, mailer (Resend), controllers | `backend/src/support/` |
| Alert `support_waiting` (gives the Inbox its nav badge) | `backend/src/admin/alerts/` |
| Email Worker | `workers/help24-mail/` (see its DEPLOY.md) |
| Dashboard Inbox, conversation, New message | `admin-dashboard/app/dashboard/inbox/` |
| Member page **Email** button | now opens New message (sent as Help24 Support), not the admin's own mail app |

Tests: backend `src/support/*.spec.ts` (27), Worker `test/mail.test.js` (7),
dashboard e2e section "support inbox" (11 checks).

## Rollout (owner steps, in order)

1. **Apply migration 138.** Done 2026-11-10.
2. **Render** (help24-backend → Environment): `RESEND_API_KEY` (a Resend API
   key with sending access for help24.co.ke; already set, checked by name
   2026-11-10) and `SUPPORT_INBOUND_SECRET` (the PowerShell line in the
   Worker's DEPLOY.md, or `openssl rand -hex 32`). Then the backend is merged
   to main and deploys.
3. **Worker:** `workers/help24-mail/DEPLOY.md` — deploy, then set
   `SUPPORT_INBOUND_SECRET` (same value) and `FORWARD_TO` (the team inbox,
   already a verified Email Routing destination).
4. **Email Routing:** support@ and info@ → Send to a Worker → help24-mail.
5. **DMARC** (Cloudflare DNS, TXT, name `_dmarc`): `v=DMARC1; p=none`.
   Resend already signs as help24.co.ke (DKIM) and sends through
   `send.help24.co.ke` (SPF), so DMARC passes; the record tells Gmail and Yahoo
   what to do with mail that fails. Tighten to `p=quarantine` after a few clean
   weeks. No `rua` for now: reports would arrive in the Inbox.
6. **Dashboard** deploy.
7. **Check:** email support@ from a personal address, see it in the Inbox,
   reply, reply to the reply.

## Phase 2: Message Help24 in the app (built 2026-11-11)

Profile → Support → **Message Help24** (it replaces the "Contact support" web
link) opens the member's one ongoing conversation with Help24, like a chat.

- **Backend** (`/support/app/thread`, `/support/app/messages`,
  `/support/app/read`; `support-app.controller.ts`): each route serves the
  SIGNED-IN member only (the Firebase identity is bound onto `user_id`). The
  first message opens the thread (label Support, `reply_via = 'app'`, titled by
  the first line); every later one joins it and reopens it if closed. A
  retried send is stored once (`client_id`). The app sees messages as the
  member's or Help24's: never notes, never which admin wrote one.
- **Staff answers** to an app thread are stored (that is delivery) and the
  member gets a `support_reply` notification and push; nothing is emailed. A
  failed push loses nothing. The dashboard marks the thread "App", says
  "Delivered in the app", and "Seen" once the member has opened it.
- **Email never joins an app thread** (a From line can be forged; the app is
  signed in), and an app message never needs an email address: members who
  signed up by phone can write too.
- **The app** (`support_thread_screen.dart`, `support_service.dart`): a
  message shows the moment it is written; a failed send is kept, marked "Not
  sent. Tap to try again", and retried with the same id. An answer arriving
  while the screen is open shows at once and its notification is marked read.
  Copy is in Dart and the icons were all in release `1b473b7`, so it ships as a
  Shorebird patch.
- **Migration 142**: `reply_via`, `member_read_at`, nullable `contact_email`,
  one app thread per member, `support_messages.client_id`.
- **Photos** (migration 143, built 2026-11-11): up to 5 per message from the
  camera or gallery, shrunk on the phone (1600 px, quality 82), type read from
  the bytes (JPG, PNG, WebP). The app asks `/support/app/attachments` for
  signed upload links under `members/<uid>/` in the PRIVATE
  `support-attachments` bucket (10 MB each, images only, enforced by Storage),
  uploads, then sends the message naming the paths; the backend refuses a path
  outside that member's prefix or never uploaded. Reads get links signed for
  an hour, in the app and in the Inbox (a copied link stops working). A
  message may be photos only; the Inbox preview says "Photo" / "N photos".

Also on 2026-11-11: the Inbox opens on **All** (answered conversations stay in
sight, marked "Waiting on member"; nothing is ever deleted), and **New message**
asks who it comes from (Help24 Support from support@, or Help24 Security from
security@); the thread keeps that sender.

## dataprotection@ (built 2026-12-04, not live)

Owner decisions: its own **Data protection** view next to Security, never in
"Every inbox"; answered from dataprotection@help24.co.ke signed "Help24 Data
Protection"; New message can start from it too. Built exactly like security@:
label `dataprotection` (migration 147 widens the CHECK), `labelFor` /
`identityFor` in `backend/src/support/support-rules.ts`, the alert detail names
dataprotection@. The privacy policy, website and app text are the advocate's,
not part of this change. The Worker needs no change: it passes the envelope
address through and the backend files it.

Rollout, in order (each production step approved separately):

1. Apply migration 147 (before the backend, or its inserts are refused).
2. Deploy the backend (Render, on merge to main).
3. Deploy the dashboard (`vercel --prod` from admin-dashboard/).
4. Cloudflare Email Routing: `dataprotection@help24.co.ke` → Send to a Worker →
   `help24-mail`.
5. Check: email dataprotection@ from a personal address; it shows only under
   Data protection; the reply arrives from "Help24 Data Protection
   <dataprotection@help24.co.ke>".

## Next phases (not built)

3. **Broadcasts:** announcements to an audience (everyone, providers,
   clients, a city, chosen people) by in-app + push, and by email from
   `Help24 <info@help24.co.ke>` with one-click unsubscribe (announcements only).
   Reach shown before sending, a test to yourself, senior and super admins
   only. The App controls announcement banner stays as it is.
4. **Later, with traffic:** SMS (Africa's Talking) and WhatsApp Business for
   urgent messages, saved replies, assigning conversations, response-time
   targets, keeping attachments in the Inbox.
