# Help24 infrastructure independence assessment

**Status:** assessment only. Nothing was migrated, deployed, created or changed.
**Date:** 2026-12-04
**Repository state:** `main` at `94738c1`
**Method:**
- A read-only audit of `mobile-app/`, `backend/`, `admin-dashboard/`, `help24_website/`, `workers/` and `supabase/`.
- Read-only queries against the live production catalog: `supabase inspect`, `supabase storage ls`, `supabase backups list`, and `supabase db query --read-only`.
- A web check of provider pricing and regions on 2026-12-04.

Every claim below is tagged where it matters:

- **[live]**: read from production today.
- **[repo]**: read from the code, with file references.
- **[verified price]**: read from the provider's own page today.
- **[estimate]**: my judgement or a figure I could not verify.

---

## 1. Executive summary

**Recommendation: stay on Supabase for now, with conditions. Do not begin a migration.**

Do three things this month. None of them is a migration:

1. **Fix backups. This is the real infrastructure risk.**
   - The production project has **no backups at all**: `backups: []`, `pitr_enabled: false` [live].
   - Help24 holds escrow, payout and dispute records. Losing the database today would be unrecoverable.
2. **Make the database reproducible outside Supabase.** Commit a schema baseline taken from the live database, and prove a restore into plain PostgreSQL works.
   - The `supabase/migrations/` folder cannot rebuild the database: `006` deletes all data and `011` breaks signup.
   - Until a baseline exists, Help24 does not really control its schema, wherever it is hosted.
3. **Adopt a containment rule.** Every new feature goes through NestJS. Nothing new talks to Supabase directly from the app or the browser. Nothing new depends on Supabase-only services.
   - This stops lock-in from growing, which is the only part of it that compounds.

Leave everything else in place. Move individual pieces only when one of the named triggers in §17 fires.

**Why not migrate now, in one paragraph.**
- Help24 does not use Supabase as "a database". It uses it as the **application server for the mobile app and the admin dashboard**. The app reads and writes **15 tables directly in 99 places** and calls 6 SQL functions. It gets chat, typing and notification updates from **Supabase Realtime**. It uploads photos and documents straight into **Supabase Storage**. It turns its Firebase login into database access through a **Supabase Edge Function**. The admin dashboard logs in with **Supabase Auth** and runs **142 direct queries**.
- Leaving Supabase therefore means rebuilding all of that in NestJS. That is roughly **80 to 130 engineering days** (§13). It also means waiting out every installed APK, because the Supabase URL and key are compiled into the app.
- In exchange you would get:
  - The same PostgreSQL engine.
  - Still no African region: DigitalOcean has none either.
  - No lower bill at any stage up to 100,000 users (§12).
  - A larger operations burden for a team that is, today, one person.

**Your assumption, challenged.** "It is easier now with 26 users" is only half true.
- **The data will stay easy to move for years.** The live database is 52 MB and storage is 42 MB.
- **What grows is code coupling, and it grows with features, not users.** About 740 call sites already depend on Supabase's API.
- So the cheap action now is to stop the coupling from growing (rule 3 above), not to pay for a migration.

**What the evidence says about control.**
- You already own the important things:
  - The schema and the SQL: plain PostgreSQL 17 plus three standard extensions.
  - The identities: Firebase UIDs, not Supabase users.
  - The money logic: in NestJS.
  - The file front doors: two Cloudflare Workers already sit in front of Storage.
- What you do not yet own is a **copy of your data** and a **reproducible schema**. Those are fixed with days of work, not months.

---

## 2. Current verified architecture

The starting assumptions in the brief, checked:

| Assumed | Verified reality |
|---|---|
| Flutter mobile app | Yes. `supabase_flutter ^2.3.0` (`mobile-app/pubspec.yaml:37`). Firebase Auth, Firebase Messaging, Google Sign-In. `cloud_firestore` is initialised but **unused** (`lib/app_firebase.dart:35`). [repo] |
| NestJS backend on Node | Yes. Node 22. One `supabase-js` client using the **service_role** key (`backend/src/supabase/supabase.service.ts:14`). **No direct Postgres driver at all.** [repo] |
| Supabase PostgreSQL | Yes. **PostgreSQL 17.6, eu-west-1 (Dublin)**, 52 MB, 71 public tables [live] |
| Supabase Storage | Yes. 6 buckets, 151 objects, about 42 MB [live] |
| Supabase Realtime | Yes. The mobile app only, on 4 tables. Backend and dashboard: no [repo] |
| Supabase Data API (PostgREST) | Yes. Used by the **app, backend, dashboard, website and the files Worker** [repo] |
| Firebase Authentication | Yes, the **only** login for app users [repo] |
| Supabase Auth | **Yes, and the brief did not list it.** The admin dashboard and partner portal log in with it (email/password, Google, password reset). The backend uses its admin API for invites. 6 rows in `auth.users` [live] [repo] |
| Supabase Edge Functions | **Yes, and the brief did not list it.** `exchange-firebase-token` is on the critical path of every app session [repo] |
| Firebase Cloud Messaging | Yes. Sent by the backend through `firebase-admin` [repo] |
| Next.js admin dashboard on Vercel | Yes. Region `dub1` (`admin-dashboard/vercel.json`) [repo] |
| Render backend | Yes. **Frankfurt, free plan, one instance**, kept awake by an UptimeRobot ping every 5 minutes (records from 2026-10-26 and 2026-11-10; not re-read today) |
| Not in the brief | **Cloudflare:** `help24-img` (public photo CDN), `help24-files` (private chat attachments, holds a service_role secret) and `help24-mail` (inbound support email). **Resend** for alert email. **Daraja** for M-Pesa. **Google Routes API.** **Shorebird** for code push [repo] |

### Who talks to Supabase directly

| Caller | PostgREST tables | RPCs | Storage | Realtime | Supabase Auth | Edge Function |
|---|---|---|---|---|---|---|
| Flutter app | **99 call sites, 15 tables/views**, plus 4 raw REST calls in the push isolate | 6 | direct upload to 3 buckets; signed upload to 2 | **5 channel types** | no | `exchange-firebase-token` |
| NestJS backend | **about 492 call sites, about 54 tables** | 25 | 5 buckets (signed URLs, deletes) | no | admin API (invites) | no |
| Admin dashboard | **142 call sites, 33 tables** (server-side, service_role) | 9 | no (via backend) | no (polls) | **login, reset, Google, partner accounts** | no |
| Website | 2 views/tables plus 1 RPC, hard-coded publishable key | 1 | no | no | no | no |
| `help24-files` Worker | `chat_messages`/`chats` lookups | 0 | private `chat-attachments` | no | no | no |
| `help24-img` Worker | 0 | 0 | public objects, anonymous | no | no | no |

The split, as the code draws it [repo]:
- **Through NestJS:** money (M-Pesa, escrow, payouts, materials advance, promotions), the job lifecycle, disputes, reports, reviews and reputation, the ranked feed, support, remote config, push dispatch.
- **Directly to Supabase:** posts and their photos, applications, the whole of chat, the notifications inbox, saved items, profiles and presence, FCM tokens, reference data, verification submission.

---

## 3. Architecture diagram

```mermaid
flowchart LR
  subgraph Phone["Android phone (Kenya)"]
    APP["Flutter app<br/>sqflite ChatStore + outbox"]
  end
  subgraph Browser["Browser"]
    ADM["Admin + partner dashboard<br/>(Next.js on Vercel dub1)"]
    WEB["help24.co.ke website<br/>(Next.js on Vercel fra1)"]
  end
  subgraph Firebase["Google Firebase"]
    FA["Firebase Auth"]
    FCM["Cloud Messaging"]
  end
  subgraph CF["Cloudflare edge"]
    IMG["help24-img<br/>img.help24.co.ke"]
    FILES["help24-files<br/>files.help24.co.ke"]
    MAIL["help24-mail"]
  end
  subgraph Render["Render, Frankfurt (free plan)"]
    API["NestJS API<br/>api.help24.co.ke<br/>7 in-process sweeps"]
    REDIS["Redis (rate limits)"]
  end
  subgraph SB["Supabase, eu-west-1 Dublin"]
    EDGE["Edge Function<br/>exchange-firebase-token"]
    REST["PostgREST /rest/v1"]
    RT["Realtime"]
    STO["Storage (6 buckets)"]
    GOT["Supabase Auth (GoTrue)<br/>admins + partners only"]
    PG[("PostgreSQL 17.6<br/>71 tables, 66 RLS policies<br/>126 functions, 51 triggers")]
  end
  DAR["Safaricom Daraja"]

  APP -- "sign in" --> FA
  APP -- "Firebase ID token" --> EDGE
  EDGE -- "HS256 JWT, user_id = Firebase UID" --> APP
  APP -- "99 table calls + 6 RPCs, JWT" --> REST
  APP -- "postgres_changes" --> RT
  APP -- "photo uploads" --> STO
  APP -- "Firebase token: money, jobs, feed, disputes" --> API
  APP -- "chat files" --> FILES
  APP -- "photo reads" --> IMG
  IMG -- "anonymous" --> STO
  FILES -- "service_role" --> STO
  FILES -- "service_role" --> REST
  ADM -- "login" --> GOT
  ADM -- "142 queries, service_role (server)" --> REST
  ADM -- "admin bearer" --> API
  WEB -- "publishable key" --> REST
  API -- "service_role, ~492 calls + 25 RPCs" --> REST
  API -- "signed URLs, deletes" --> STO
  API -- "admin session check" --> GOT
  API -- "push" --> FCM
  API -- "STK / B2C" --> DAR
  DAR -- "callbacks" --> API
  MAIL -- "signed POST" --> API
  REST --> PG
  RT --> PG
  STO --> PG
  GOT --> PG
  FCM -. "push" .-> APP
```

**How a chat message moves.**
1. The app writes the message into its local outbox.
2. If there is an attachment, the app sends it with `PUT files.help24.co.ke`.
3. The app inserts the row into `chat_messages` through PostgREST, using a client-generated id. A duplicate (Postgres error 23505) counts as already sent.
4. The app updates `chats.last_message`.
5. The app calls `POST /notifications/chat-message` on NestJS, which sends the FCM push.
6. The receiving phone hears the change in one of two ways:
   - **Realtime**, when the chat is open.
   - **The push**, when the app is in the background. The background isolate then fetches the message over raw REST and stores it in its local SQLite.
7. Seen and delivered markers are updates to the same rows.

---

## 4. Supabase dependency inventory

### 4.1 PostgreSQL

| Item | Finding |
|---|---|
| Version, region | PostgreSQL 17.6, eu-west-1 [live] |
| Size | 52 MB total, but only **2.2 MB of table data**. Indexes are 32 MB, of which 27 MB sit on `posts` (85 rows), most likely index bloat. 144 MB of WAL [live] |
| Rows | `users` 26, `posts` 85, `chat_messages` 237, `transactions` 45, `escrow` 17, `disputes` 5. Largest table `user_interactions`, about 6,400 rows [live] |
| Objects | 71 tables (70 with RLS on), 66 policies, **126 functions (64 SECURITY DEFINER)**, 51 triggers, 8 views. No materialised views, no enums (CHECK constraints instead), no partitions [live] [repo] |
| Extensions | `pgcrypto`, `pg_trgm`, `uuid-ossp`, `pg_stat_statements`. `pg_net` and `supabase_vault` are installed by the platform but **not used anywhere** [live] [repo] |
| Scheduled jobs | **None in the database.** No pg_cron, pg_net calls or database webhooks. All 7 sweeps run in NestJS (`PeriodicTask`) [live] [repo] |
| RLS identity | Policies compare `auth.jwt() ->> 'user_id'` to the Firebase UID stored as text in `users.id`. Trusted-caller checks read `request.jwt.claims ->> 'role' = 'service_role'` (migrations 098, 114, 116, 135, 145) [repo] |
| Supabase-only pieces | The `auth.jwt()` function, the roles `anon`/`authenticated`/`service_role`, and PostgREST setting `request.jwt.claims` for each request. Also `auth.users` (FK from `partner_logins`), `auth.audit_log_entries` (read by `security_auth_events()`), the `storage.*` schema, the `supabase_realtime` publication, and `NOTIFY pgrst` [repo] |
| Connection pooling | Not used. Nothing connects to Postgres directly; every caller goes through PostgREST [repo] |
| Transactions | Money paths are **not** wrapped in database transactions. They are sequential PostgREST writes guarded by conditional (compare-and-set) updates, plus 2 finance-repair RPCs (`backend/src/transactions/transactions.service.ts:111-130`). This would be no worse on another host, and no better [repo] |
| **Backups** | **None.** `supabase backups list` returns `backups: []`, `pitr_enabled: false` [live]. On Supabase Pro the API would list 7 daily backups, so this strongly suggests the **Free plan**. **Confirm in the dashboard** |
| Migration ledger | Partial: only 099 onwards is recorded. The folder is **not replayable**: `006_clean_data_reset.sql` deletes all marketplace data, and `011` would break signup (`docs/migration-ledger-evidence-report.md`) [repo] |

**How hard is moving the database itself?**
- The SQL ports cleanly. The repo already proves it: `supabase/tests/trust-safety/replica_schema.sql:15-35` recreates `auth.jwt()` and the three roles on vanilla PostgreSQL 17.6 and runs the trust-and-safety suite against it.
- **The database is not the hard part. PostgREST is.** Without PostgREST, nothing sets `request.jwt.claims`, so every RLS policy and every app call stops working. Any move of the database has to either:
  - keep a PostgREST-compatible layer running (self-host PostgREST), or
  - come **after** the app, dashboard and backend have stopped using the Data API.

### 4.2 Storage

| Bucket | Public | Live objects / size | Written by | Read by |
|---|---|---|---|---|
| `post-images` | yes | 105 / 11.8 MB | **App, direct upload** (`storage_service.dart:83-165`) | `img.help24.co.ke` Worker; deleted by the backend (`backend/src/jobs/post-photos.ts`) |
| `profiles` | yes | 11 / 1.2 MB | App, direct, owner folder only | img Worker |
| `chat-attachments` | no | 31 / 28.6 MB | `help24-files` Worker (service_role) | Worker, after a Firebase token check; 10-minute admin links from the backend |
| `dispute-evidence` | no | 1 / 0.2 MB | App, through a **backend-issued signed upload URL** | backend signed URL |
| `support-attachments` | no | 3 / 0.4 MB | App, through a backend-issued signed upload URL | backend |
| `provider-verifications` | no | no file objects | App, direct, owner folder only (RLS) | backend signed URLs; the sweep deletes them |

[live] [repo]

- **Security finding [live].** `post-images` has two permissive policies, "Anyone can upload to post-images" and "Allow uploads 1hys5dx_0", that let the **`public` role, including anonymous callers**, INSERT. Anyone holding the publishable key, which ships in the APK, can upload up to 5 MB per file into a public bucket. Update and delete are not open. **Closed 2026-12-04 by migration 148** (`post_images_insert_signed_in`: signed-in members only, `posts/<file>` or their own `avatars/<uid>.<ext>`), applied by the owner and verified live the same day.
- **Image processing:** client-side only (thumbnails are produced on the phone). There is no server-side transformation; Supabase image transforms are not used.
- **Stored URLs carry the Supabase origin.** `post_images` rows and avatars hold `https://taohzhnvaitrpxcyjflq.supabase.co/storage/v1/object/public/...`. The app (`utils/photo_urls.dart`) and both Workers parse that format. A storage move must rewrite these rows, or keep a redirect for the old URLs.

### 4.3 Realtime [repo]

Only `postgres_changes` is used. There is no Broadcast and no Presence.

| Channel | Table / events | Drives |
|---|---|---|
| `chat_messages_ins/upd:<chat>` | `chat_messages` INSERT/UPDATE | the open thread: new messages, seen/delivered ticks, delete-for-everyone, **live location** (journey updates are message updates) |
| `chats_sync:<uid>` | `chats` INSERT/UPDATE | prompts ChatSync to re-sync the conversation list |
| `chat_row:<chat>` | `chats` UPDATE | the typing indicator (`typing_user_id`, `typing_at`) |
| `notifications:<uid>` | `notifications` INSERT/UPDATE | in-app inbox and badge |
| `applications:<post>` | `applications` INSERT | the applicant list |

- **Online presence is not realtime.** The app writes `users.last_seen` every 60 s and the chat screen polls it.
- 9 tables are in the publication [live]. The 4 dispute tables and the legacy `messages` are published but have **no subscribers**.
- `chat_messages` uses `REPLICA IDENTITY FULL`.

**Important for any replacement.** The chat client already treats Realtime as a *hint*, not as the source of truth:
- ChatSync pulls by cursor (`chats.updated_at`) and keeps a 15 s poll, relaxed to 60 s once Realtime proves alive.
- The outbox dedupes on client-generated ids.
- Pushes trigger a sync.

So Realtime can be swapped without touching ChatStore, the outbox or the sync model (`chat_sync.dart`, `outbox_delivery.dart` already define `ChatSyncTransport` and `OutboxTransport` seams).

### 4.4 Data API [repo]

Covered in §2 and §7. The direct surface is about **740 call sites**:

| Caller | Call sites |
|---|---|
| App | 99 plus 4 raw |
| Backend | about 492 |
| Dashboard | 142 |
| Website | 3 |

Plus 44 RPC call sites (6 app, 28 backend, 9 dashboard, 1 website). The code also relies on PostgREST-specific behaviour:
- Error codes: PGRST116, PGRST202, PGRST204, PGRST205, PGRST303.
- `{data, error}` returns instead of exceptions.
- `.or()` filter strings and `onConflict` upserts.

### 4.5 Authentication [repo]

**App users: Firebase only.** The flow:
1. The user signs in with Firebase Auth by phone OTP, email/password or Google.
2. `SupabaseAuthBridge` (`mobile-app/lib/services/supabase_auth_bridge.dart:78-185`) sends the Firebase ID token to the Edge Function `exchange-firebase-token`.
3. The function checks the token against Google's certificates.
4. It signs an **HS256 JWT with the project's JWT secret**, carrying `{role:'authenticated', user_id:<firebase uid>, sub:<uid>}` and valid for 1 hour.
5. It records the sign-in via `record_member_sign_in`.
6. The app caches the JWT for 50 minutes and attaches it to every SDK call (`http_client_with_token.dart`). On a 401 it refreshes once and retries.

Other paths:
- The FCM background isolate repeats the exchange over raw HTTP (`delivery_receipts.dart:161-190`).
- Firebase is **not** set up as a Supabase third-party auth provider (`supabase/config.toml` has no auth section).
- **NestJS verifies the raw Firebase token itself** (`backend/src/common/auth/token-verifier.service.ts:123`) and never touches the bridge.

**Admins and partners: Supabase Auth.**
1. The dashboard signs in with GoTrue (`LoginForm.tsx:129`, `GoogleButton.tsx:87`).
2. It maps `auth.users.id` to a Help24 user through `user_auth_identities`, then checks `users.role` (`lib/admin-identity.ts:233`).
3. It swaps the GoTrue token for a backend-minted opaque admin token (`backend/src/admin/auth/admin-auth.service.ts:521`).

Partner logins are created with `auth.admin.createUser` (`admin-dashboard/app/partners/actions.ts:77-100`).

**Every admin is already a Help24 user with a Firebase UID** (this is the identity-linkage model). So Supabase Auth is a second credential layered on top of Firebase.

### 4.6 Other Supabase services

| Service | Used? |
|---|---|
| Edge Functions | `exchange-firebase-token` (critical). `send-chat-push` is a disabled stub with no callers |
| Vault / pgsodium | Installed, unused. Secrets live in env vars |
| pg_cron / scheduled functions | No |
| Database webhooks / pg_net | No |
| Queues | No. The backend's outbox is the `system_events` table, processed by a 60 s sweep |
| Logs / monitoring | Only Supabase's built-in logs. Admin performance work used `edge_logs`. No external APM anywhere |
| Backups | **None (see 4.1)** |
| Supabase CLI | Used for `inspect` and migrations (139 and 146 were applied through the CLI) |
| GoTrue email templates | Custom templates in `admin-dashboard/supabase-auth-emails/` |

---

## 5. Storage alternatives

The brief asked for one S3-compatible pick.

| | Supabase Storage (today) | Cloudflare R2 | DigitalOcean Spaces | AWS S3 | MinIO, self-hosted |
|---|---|---|---|---|---|
| Storage price | in Pro quota (100 GB), then $0.021/GB | $0.015/GB-mo, first 10 GB free | $5/mo includes 250 GiB, then $0.02 | about $0.023/GB [estimate] | your disks |
| Egress | 250 GB in Pro, then $0.09/GB | **$0** | 1 TiB included, then $0.01/GiB | about $0.09/GB after 100 GB | your bandwidth |
| S3 API | partial (it has an S3 endpoint) | yes, with gaps: no bucket policies, ACLs or object lock; region `auto` | yes | reference | yes |
| Africa location | no | no (hints: EU/US/APAC only) | no | af-south-1 Cape Town (opt-in) | wherever you host it |
| Fits Help24's existing pieces | current | **native binding in the two Workers you already run** | new provider | new provider | new servers to run |
| Operations | none | none | low | low to medium (IAM) | high (disks, HA, upgrades) |

[verified price] for Supabase, R2 and Spaces. S3 per-GB figures are [estimate].

**Recommendation: Cloudflare R2, but only when a trigger fires.** It is not worth migrating now.

Why R2 over Spaces for Help24 in particular:

1. **The seam already exists.**
   - `help24-img` and `help24-files` already sit between users and the bucket.
   - Switching their upstream from Supabase Storage to an R2 binding is a Worker change. The app keeps calling `img.help24.co.ke` and `files.help24.co.ke`.
   - With Spaces, the Workers would make an extra cross-provider hop.
2. **Zero egress** fits a photo-heavy marketplace whose readers are far from every bucket region anyway.
3. **Cost stays at $0 for a long time.** At 42 MB you are 0.4% of the free tier.

The case for waiting: Supabase Storage already sits behind your own domains and is in the Pro quota. Today, moving would buy almost nothing except one fewer Supabase dependency.

**What a storage move would really involve [repo]:**
- The app uploads directly to `post-images` and `profiles`. Change those to presigned or Worker uploads, which also closes the anonymous-upload hole.
- Replace the backend's signed-URL code for 4 private buckets (`dispute-storage.service.ts`, `report-evidence.service.ts`, `support-storage.service.ts`, `verifications.service.ts`).
- Move the per-bucket size and MIME limits into the code that issues uploads. R2 has no bucket-level limits like these.
- Rewrite the stored URLs.
- Copy 151 objects.

**MinIO is not recommended.** It means self-hosting disks and replication for 42 MB of data, which buys a feeling of control at a real cost in reliability.

---

## 6. Realtime alternatives

| Option | Multi-instance | Auth | Ops | Verdict for Help24 |
|---|---|---|---|---|
| **Supabase Realtime (today)** | managed | RLS on the subscribed rows | none | **Keep.** Pro includes 5M messages and 500 peak connections; usage is far below that |
| NestJS + Socket.IO + Redis adapter | yes, via the Redis adapter | verify the Firebase token on connect, check chat membership on join | medium | **Best replacement when a trigger fires** |
| NestJS + plain `ws` | needs your own pub/sub | same | medium | Lighter client; you write reconnection yourself (Socket.IO gives it to you) |
| Postgres LISTEN/NOTIFY | needs a fan-out layer | n/a | low | Good as the **event source** feeding the socket layer, not as a transport |
| Redis Pub/Sub / Streams | yes | n/a | low (managed Redis) | Pub/Sub is enough for nudges. Streams only if you need replay, which the cursor sync already provides |
| NATS | yes | own | medium to high | Overkill at this size |
| Ably / Pusher | managed | token auth via backend | low | Ably free tier 6M msgs/mo, 500 connections; Pusher free 100 connections [verified price]. Swaps one vendor for another |

**If and when Realtime is replaced, the design should follow what the client already does.**
- **The database stays the source of truth.** The socket only says "chat X changed" or "you have a notification". The client then runs its existing cursor sync over HTTP.
- **This makes duplicates and gaps harmless.**
  - A reconnect is a resync.
  - A duplicate nudge is a no-op.
  - A missed nudge is caught by the poll that already exists.
  - Message identity stays the client-generated UUID, so the outbox dedupe does not change.
- **Authentication:** verify the Firebase ID token on connect (NestJS already does this) and re-check it on expiry. Before joining `chat:<id>`, check membership in `chats`. That is the server-side equivalent of `chats_participant` RLS.
- **Horizontal scaling:** use the Socket.IO Redis adapter or Redis pub/sub between instances. Instances keep no per-connection state that matters.
- **Typing and live location** become ephemeral socket events. They stop being database writes, which removes a lot of `chats` and `chat_messages` UPDATE churn.

**One precondition.** WebSockets need an always-on backend. The current Render **free** instance sleeps without the UptimeRobot ping and restarts at will. A self-hosted realtime layer must not be built on it.

---

## 7. Data API assessment: should NestJS be the authoritative API?

**Yes, as the direction of travel. No, as a project.**

Arguments for it, taken from this repo rather than from general principle:

1. **Security has repeatedly broken at the direct-access boundary.** Examples from the git history and memory records:
   - In August 2026 an anonymous `PATCH /rest/v1/users` could set `is_verified` and `role`, and could redirect payout phone numbers.
   - Fixed by 098 and 103, closed again by 129 and 130.
   - Today's anonymous upload to `post-images`.

   Every one of these existed because the app talks to the database with a key that ships in the APK. Under NestJS, authorisation is ordinary code with tests (69 spec files run with no live Supabase), not policy text spread across 66 policies.
2. **Latency.** Dublin is about **182 ms** from Nairobi; Frankfurt about 145 ms [verified, WonderNetwork 2026-12-04]. The app opens chats and notifications with several sequential PostgREST calls (chats, then `public_profiles`, then `chat_messages`). One backend endpoint returning the joined shape saves round trips. That matters more than any change of hosting provider. This repeats the September measurement: Postgres adds about 0 ms, and the round trip is everything.
3. **Portability.** Once only NestJS touches the database, the database is a connection string and the move in §4.1 becomes Low/Medium.

Arguments against doing it now:
- **It is the bulk of the cost.** It covers 99 app call sites, 4 raw REST calls in the push isolate, 6 RPCs and Realtime.
- **Old APKs keep calling PostgREST until they are forced to update.** The `min_version` hard gate exists and Shorebird can patch 1.0.13, so this is manageable but adds calendar time.
- **The backend freeze rule.** Backend changes need a named driver with production evidence. Security findings qualify; "independence" on its own does not.

**How to get there without a project.** Move one feature behind NestJS each time a real driver touches it:
- First: posts, applications and saved items. They are simple, low-risk and security-relevant.
- Then: profiles and FCM tokens.
- **Chat last.** It works, it is local-first, and it is the most sensitive.

The backend's own ~492 PostgREST calls use service_role, so they gain nothing security-wise from a SQL driver. Leave them alone until the database actually moves.

---

## 8. PostgreSQL hosting comparison

| | Supabase (today) | DigitalOcean Managed PG | AWS RDS | GCP Cloud SQL | Neon | Render PG | Aiven |
|---|---|---|---|---|---|---|---|
| Entry price | Free; Pro $25 includes Micro | **$15.15** single node 1 GiB [verified] | db.t4g.micro about $12 eu-west-1 [estimate] | about $8 to $26 [estimate] | Free; usage-based from $0 | $6 to $19 [verified] | Free; Startup from $75 [verified] |
| HA | compute add-ons; read replicas | **As of 30 Nov 2026, new HA needs Advanced Edition from $130** [verified] | Multi-AZ, about 2x | yes | built in | Pro plans | yes |
| Backups / PITR | Pro: 7 daily; **PITR +$100/mo** [verified] | daily plus **7-day PITR included** [verified] | automated plus PITR included | included | branch history | included on paid | included |
| Africa region | no | **no** | **af-south-1 Cape Town** (opt-in) | **africa-south1 Johannesburg** | no | no | yes, on AWS/GCP/Azure SA |
| Comes with API, Auth, Realtime, Storage | yes | no | no | no | no | no | no |

**Notes on DigitalOcean:**
- It is a reasonable host for plain PostgreSQL: simple, predictable, with included PITR.
- It gives Help24 nothing that Supabase lacks except included PITR, which Supabase sells for $100.
- It is **not closer to Kenya**: its nearest regions are FRA1, LON1, AMS3 and BLR1.
- The new rule (30 Nov 2026) that HA needs Advanced Edition at about $130/month removes its cost advantage at the point where you would want HA.
- If you ever leave, there are stronger candidates:
  - **AWS af-south-1** or **GCP africa-south1**, if latency to Kenya becomes the reason. Both put database and backend together in Southern Africa at about 50 to 70 ms from Nairobi.
  - **Neon** or **Render Postgres**, if simplicity is the reason. Render Postgres sits beside the existing backend.

---

## 9. Authentication assessment

**Keep Firebase Authentication. Nothing in this assessment argues for replacing it.**
- 100% of marketplace data hangs off Firebase UIDs.
- Phone OTP, Google, email and account linking are built on it.
- Shorebird-patched clients depend on it.

Two pieces are Supabase-specific and worth knowing about:

1. **The token bridge (Edge Function).**
   - It is small (203 lines), portable and on every session's critical path.
   - It signs with the project's **legacy symmetric JWT secret**. Supabase has introduced asymmetric JWT signing keys; **confirm how long the legacy secret stays supported**, because if it is retired the bridge stops working.
   - Options, in order of preference:
     - (a) Move the same minting into NestJS (`POST /auth/exchange`), keeping identical claims. Zero schema change, and it removes the Deno runtime dependency. Old APKs keep calling the Edge Function until `min_version` retires them, so both would run in parallel.
     - (b) Configure Supabase's native Firebase third-party auth. Firebase ID tokens already carry `user_id`, so the RLS predicates would hold. It needs a `role` claim added on the Firebase side, which is Identity Platform work.
   - Neither is urgent. Do (a) the next time the bridge needs a change.
2. **Admin/partner login on Supabase Auth.**
   - This is the most "Supabase-shaped" dependency outside the database.
   - Every admin already has a Firebase identity, so the natural replacement, **when** Supabase is being left, is Firebase Auth for the dashboard too. The website already ships the Firebase web SDK.
   - That would delete `user_auth_identities`' supabase provider path, the GoTrue email templates and `auth.admin.*` calls.
   - Effort: Medium. Benefit today: none beyond independence.

**Preserving identities.** No user identity lives in Supabase except the 6 `auth.users` rows (admins and partners). App users would see no change in any option above.

---

## 10. Recommended target architecture

This is the long-run shape. Reach it incrementally, and only as far as triggers require.

```
Flutter ──Firebase token──► NestJS (modular monolith, ≥2 paid instances)
   │                          ├── PostgreSQL (managed; Supabase today, any host later)
   │                          ├── Redis (rate limits, socket fan-out, sweep leases)
   │                          ├── object storage via presigned URLs (Supabase today, R2 later)
   │                          ├── WebSocket gateway (nudges only; DB stays the truth)
   │                          └── Firebase Admin (verify tokens, FCM)
   └──► img./files. Cloudflare Workers ──► object storage
Admin dashboard ──► NestJS only (Firebase login for admins)
```

**Remains unchanged:**
- Firebase Auth, FCM, Daraja integration and payment records.
- NestJS as a modular monolith.
- ChatStore, the outbox and the sync model.
- Vercel for the dashboard and website.
- Cloudflare Workers and email routing.
- The existing schema, SQL functions, hash-chained ledgers and append-only triggers. These are plain PostgreSQL and port as-is.

**Not worth replacing:**
- Firebase Auth.
- PostgreSQL itself, for speed (measured: not the bottleneck).
- MinIO or self-hosted Postgres in place of managed services.
- NATS or microservices.
- Supabase Realtime, while it is under quota.

**Should always stay managed:** the database, backups, object storage, Redis, auth, push and DNS/CDN. Help24 has no operations staff; anything self-hosted becomes the founder's pager.

---

## 11. Geography and data residency

**Latency from Nairobi** (WonderNetwork averages, 2026-12-04, plus Globalping cloud probes):

| Location | RTT from Nairobi |
|---|---|
| Johannesburg | 53 ms |
| Cape Town | 68 ms (AWS af-south-1 endpoint: 73 ms) |
| London | 133 ms |
| Frankfurt | 145 ms (Render backend) |
| **Dublin** | **182 ms (Supabase today)** |

What this means:
- **No candidate provider has an African region**: not Supabase, DigitalOcean, Render, Neon or R2.
- **There is no hyperscale cloud region in Kenya.** The Microsoft/G42 Olkaria project was reported stalled in May 2026.
- **The only real latency gain** is moving the backend and database together to Johannesburg or Cape Town (GCP, AWS or Azure). That would roughly cut each app round trip by 100 to 130 ms.
  - It only pays off fully once the app talks to NestJS rather than to Supabase directly.
  - It brings hyperscaler operational complexity.
  - Individual Kenyan mobile networks may still route via Europe. **Measure from Safaricom and Airtel phones before deciding.** In September, TLS handshakes alone varied from 99 to 567 ms.
- **A cheaper in-between step**, if you ever create a new Supabase project anyway: put it in **eu-central-1 Frankfurt**, next to Render. Backend-to-database calls drop from about 20 ms to about 1 ms, and app calls save about 35 ms. On its own this is not worth a migration.

**Data residency [verified substance, section numbers from memory]:**
- Kenya's Data Protection Act 2019 allows commercial personal data to be transferred abroad with documented safeguards, adequacy, necessity, or consent. Sensitive data needs consent plus safeguards.
- Mandatory in-Kenya processing (s.50 / Regulation 26) covers state functions such as civil registration, elections, revenue and public health. It does not cover a private marketplace.
- **Two things to put to counsel:**
  - Whether escrow handling makes Help24 "financial services" for ODPC registration.
  - The April 2026 ODPC cross-border transfer guidance note, which I could not read.
- **Neither answer changes with the hosting provider.** Every candidate is outside Kenya.

---

## 12. Cost estimates

Assumptions, by stage:

| Stage | Monthly active users | DB | Storage | Peak sockets | Chat volume |
|---|---|---|---|---|---|
| 1 | 26 | < 100 MB | < 1 GB | 10 | trivial |
| 2 | 1,000 | about 1 GB | about 20 GB | 100 | — |
| 3 | 10,000 | about 10 GB | about 200 GB | 1,000 | 2M messages/mo |
| 4 | 100,000 | about 100 GB | about 2 TB | 10,000 | 20M messages/mo |

- Photo egress is mostly absorbed by the Cloudflare cache.
- Prices are USD per month.
- Supabase, DigitalOcean, R2 and Render figures are [verified price]. Totals are **[estimate]**.
- Vercel, Firebase phone-auth SMS and Daraja fees are the same in both columns and are excluded. **Firebase phone OTP SMS is likely the largest variable cost at scale; check it separately.**

| Stage | A: Supabase + Render (hardened) | B: DigitalOcean + R2 + self-run realtime |
|---|---|---|
| **26 users** | Supabase Pro $25, Render 0.5 CPU $7, Redis free tier $0, R2 $0: **about $32** | DO PG 1 GiB $15, App Platform $10, Valkey $15, Spaces $5 or R2 $0: **about $40 to $45**, no HA |
| **1,000** | Pro $25, Render 1 CPU/2 GB $25, Key Value $10: **about $60** | PG 2 GiB $30, app $12 to $25, Valkey $15: **about $57 to $70** |
| **10,000** | Pro $25 + Medium $60 (−$10 credit), Render 2× $25, KV $20, realtime/egress overage $0 to $20: **about $145 to $165** (+$100 for PITR) | PG 4 GiB $61 (HA = Advanced, $130+), app 2× $25, Valkey $15 to $30, Sentry/uptime about $30: **about $155 to $170**, or **about $225 to $240** with HA |
| **100,000** | Pro + Large $110 or bigger [estimate] (−$10 credit), PITR $100, Render 3 to 4× $85, KV $60, realtime peak about $95, egress about $50: **about $690 to $870** | Advanced PG HA about $260 to $500, app 3 to 4× $50, Valkey HA $60, monitoring $50 to $100: **about $520 to $860** plus on-call |

Read the table this way:
- **The bills are comparable at every stage. Neither architecture is clearly cheaper.** B is slightly cheaper at the top only if you accept running realtime and admin auth yourself.
- **Architecture B's real cost is the 80 to 130 engineering days** in §13, plus permanent ownership of realtime, auth for admins, and authorisation code.
- At the founder's opportunity cost, that is worth more than a decade of the Architecture A bill at the 1,000-user stage.
- **Cost is not a reason to move**, unless Supabase pricing changes materially (trigger T4 in §17).

---

## 13. Migration complexity and risk matrix

Effort is in engineering days for one experienced engineer who knows the codebase. It excludes waiting for old APKs to age out.

| # | Component | Complexity | Days | Main regression risk |
|---|---|---|---|---|
| 1 | Backups, off-platform dump, restore drill | **Low** | 1 to 2 | none (read-only) |
| 2 | Live schema baseline (replace the non-replayable folder) | Medium | 2 to 3 | a baseline that drifts from live; verify object by object |
| 3 | Sweep leases for >1 backend instance | Medium | 2 to 3 | duplicate SLA decisions and duplicate pushes (`decisions.service.ts:197-216` is read-then-write today) |
| 4 | Token bridge into NestJS | Low/Medium | 2 to 3 | **every session**; claims must match exactly; old APKs need the Edge Function kept |
| 5 | Storage to R2 | Medium | 6 to 10 | broken photo URLs; private files exposed if presigned scope is wrong; dispute evidence |
| 6 | Dashboard data to a server-side SQL driver | High | 6 to 9 | admin finance pages; the "confident zero" class of bug |
| 7 | Admin/partner login off Supabase Auth | Medium | 4 to 6 | admins locked out; invite and reset flows |
| 8 | Website | Low | 0.5 to 1 | public provider card |
| 9 | App data (non-chat) behind NestJS | **Very high** | 15 to 25 | posting, applying, profile edits; old APKs |
| 10 | Chat data plus realtime | **Very high** | 15 to 25 | message loss or duplication, ticks, live location, background push ingest |
| 11 | Backend PostgREST to a SQL driver | High | 15 to 25 | **money paths**: ~42 `transactions` and ~27 `escrow` call sites; compare-and-set semantics must be kept exactly |
| 12 | Database move: dump/restore, roles, cutover | Medium (after 6, 9, 10, 11) / Very high (before) | 4 to 6 | payment callbacks arriving during cutover |
| 13 | Device QA, release cycles, `min_version` raise | High | 8 to 12 | stranded users on old builds |
| | **Full exit (D)** | | **about 80 to 130** | |
| | **Recommended now (1, 2)** | | **about 3 to 5** | |

**Where regressions would hurt most:**
- **Payments.** Daraja callbacks hit NestJS, so they are unaffected by a storage or realtime change. Item 11 rewrites the very calls that claim and release money. It needs the full settlement test suite and a sandbox end-to-end run before cutover.
- **Chat.** Item 10 touches the background FCM isolate, which uses hand-written REST URLs. It is the easiest place to break silently.
- **Auth.** Item 4: a claim mismatch locks every user out of every direct table.
- **Disputes.** Evidence lives in a private bucket reached only through signed URLs.
- **Accounts.** The `users` privileged-column trigger and name-cooldown trigger must survive any move. They are SQL, so they will, provided the trusted-caller role check is reproduced.

---

## 14. Recommended sequence

The options in the brief:

- **A. Keep Supabase and reduce platform-specific dependencies gradually: recommended.**
- B. Move only PostgreSQL: not possible without first doing most of C, because of PostgREST.
- C. Migrate in stages: what A turns into if the triggers fire.
- D. Replace everything: not justified at this stage.

**Now (this month, about 3 to 5 days, the user's approval needed for anything touching production):**
1. **Backups.**
   - Confirm the plan in the Supabase dashboard. Moving to Pro ($25) gives 7 daily backups.
   - Separately, set up a nightly `pg_dump` (schema and data) to storage you own, such as an R2 bucket with encryption and lifecycle rules. Run it from GitHub Actions or the backend with a read-only role.
   - **Rehearse a restore** into vanilla PostgreSQL 17, reusing the auth shim from `tests/trust-safety/replica_schema.sql`. Record the timing.
   - Target RPO 24 h, then 5 min once PITR is justified (first real money volume).
2. **Schema baseline.** Take `pg_dump --schema-only` from live and commit it as the canonical schema. Freeze the old folder as history (the evidence report's §5).
3. **Close the anonymous `post-images` upload.** This is a security driver. It needs its own approval and a check that every live upload path carries a JWT.
4. **Move Render off the free plan.** Not Supabase, but a bigger reliability risk than anything in this document: money sweeps stop if the instance sleeps.

**Policy from now on (zero cost):**
5. New features go through NestJS. No new client-direct tables, RPCs, buckets or realtime channels.
6. No new Supabase-only services: no Edge Functions, pg_cron, Vault, Broadcast/Presence, or Supabase Auth for app users.
7. Keep SQL standard. That is already true.

**Later, each only when its driver appears:**
8. Move app features behind NestJS one at a time: posts, applications and saved items first; profiles and FCM tokens next; chat last.
9. Move the token bridge into NestJS (next time it needs a change, or if the legacy JWT secret gets a sunset date).
10. Storage to R2 behind the existing Workers (trigger T3).
11. Realtime to a NestJS gateway on paid, always-on instances with Redis (trigger T2).
12. Admin login to Firebase, and dashboard reads through NestJS or a server-side SQL driver.
13. Only when 8 to 12 are done: move PostgreSQL. By then it is a Medium-complexity dump/restore with a short maintenance window, using the existing fail-closed maintenance switch in `/config`.

---

## 15. Rollback and disaster recovery

**Today's disaster-recovery posture: none.**
- There are no backups, and the migration folder cannot rebuild the schema.
- RPO is effectively "everything". RTO is "unknown, possibly never".
- This is the most important finding in the document.

**Target posture after step 1:**
- Supabase daily backups (Pro).
- An independent nightly logical dump in an account you control, kept for 30 days.
- A restore drill every quarter, with the result written down.
- A runbook that brings up the dump in vanilla PostgreSQL and points a staging backend at it.

**For any future cutover (step 13):**
1. Rehearse twice on a staging copy restored from the latest dump, with row-count and checksum comparison on every table. Money tables need sums by status.
2. Announce, then enable the maintenance switch. Money callbacks: Daraja retries, but **check for in-flight STK and B2C transactions first**. Cut over only with zero `payout_pending` or `pending` rows.
3. Dump, restore, verify counts, and repoint the backend.
4. Keep the Supabase project **intact and read-only for at least 30 days**. Rollback means repointing the backend.
5. Retire the old project only after one full payout cycle and one dispute cycle have been verified on the new host.

---

## 16. Security considerations

Any replacement must keep or improve each of the following:

- **Authorisation:**
  - The 66 RLS policies are the current authorisation model for direct callers.
  - Moving a feature behind NestJS must move its predicate into service code **with a test per predicate** before the policy is removed.
  - Never drop a policy first.
- **Trusted-caller checks:** migrations 098, 114, 116, 135 and 145 rely on `request.jwt.claims.role = 'service_role'`. On any new host, the backend's database role must still satisfy these checks, or the guard functions must be rewritten to use a role-based test. They must not be dropped.
- **Least privilege:** today the backend, dashboard and files Worker all hold **service_role**, which is full bypass. A future direct-SQL setup should use separate roles, for example `help24_api` (no DDL) and `help24_readonly` for analytics and dumps.
- **Secrets:**
  - No privileged key is in a client bundle (the `.next/static` scan was clean).
  - The publishable key and URL are in the APK and the website, by design.
  - **Two weak spots:**
    - `admin-dashboard/lib/supabase-server.ts`, `lib/admin-identity.ts` and `lib/partners/access.ts` lack `import "server-only"`.
    - `help24-admin-token.txt` sits at the repo root (git-ignored, not tracked).
- **Encryption:** in transit (TLS everywhere; Android `network_security_config` restricts `supabase.co` to TLS) and at rest (provider-managed on every candidate). Off-platform dumps must be encrypted.
- **Upload validation:** today it is bucket-level size and MIME limits plus magic-byte sniffing in the img Worker. R2 has no bucket limits, so these must move into the presigned-URL issuer.
- **Audit:** the sha256-chained payout and moderation ledgers are plain SQL and port intact. `security_auth_events()` reads `auth.audit_log_entries`, which disappears with Supabase Auth, so plan a replacement event source.
- **Monitoring:** there is **no error tracking or APM anywhere**. A host change does not fix this; adding Sentry or similar is independent and cheap.
- **Rate limiting:** Redis-backed and cluster-safe already, but it falls back to per-instance limits if Redis is down.

---

## 17. Final recommendation

**Should Help24 begin moving away from Supabase now? No. Remain on Supabase, harden it, and contain the coupling.**

The reasoning, tied to this codebase:

1. **Supabase is your application server, not just your database.** About 740 call sites, 6 storage buckets, 5 realtime channels, one Edge Function on every session and the admin login all depend on it. Leaving is 80 to 130 days of rewriting code that works, plus waiting out installed APKs. At 26 users that time belongs to supply, the marketplace's binding constraint, not to infrastructure.
2. **Moving buys none of the stated goals today.**
   - **Not speed:** the database adds about 0 ms; distance and round trips cost everything, and DigitalOcean is no closer.
   - **Not cost:** the bills are comparable at every stage (§12).
   - **Not portability of data:** it is plain PostgreSQL 17 and 42 MB of files.
3. **The control you lack is cheap to gain**: backups you hold, a schema you can rebuild, and a rule that stops new coupling.

Owning the architecture, controlling the data and running servers are three different things:

| | Status |
|---|---|
| Owning the architecture | Mostly true already; the containment rule finishes it |
| Controlling the data | Not true today (no backups); fixed in days |
| Running servers | Not worth wanting yet |

**What could go wrong by staying:**
- Supabase prices, limits or the legacy JWT secret change.
- A Supabase outage takes chat and posting down. Money flows still work, through NestJS.
- Coupling keeps growing if the containment rule is not enforced.

**What could go wrong by moving:**
- A regression in payments, chat or auth while the user base is fragile.
- Old APKs breaking.
- An unstaffed on-call load.

**Triggers that justify starting staged migration (step 8 onward):**

| | Trigger |
|---|---|
| T1 | Latency measured from Safaricom/Airtel phones shows Africa-hosted infrastructure would cut user-visible load time materially, **and** you are ready to host backend and database together in Johannesburg/Cape Town |
| T2 | Realtime peak connections approach the Pro quota (500), or realtime cost exceeds about $100/mo, or you need delivery guarantees Supabase Realtime cannot give |
| T3 | Storage or egress overage exceeds about $50/mo, or the anonymous-upload class of issue recurs |
| T4 | Supabase pricing, plan limits or terms change materially, or the legacy JWT secret gets a sunset date |
| T5 | A regulator, a payments partner or a funder **requires** a specific region, certification or contract that Supabase cannot provide |
| T6 | More than one significant Supabase incident in a quarter that measurably hurt users |
| T7 | A second engineer joins and the remaining direct-client surface is under about 30 call sites, at which point the database move becomes a Medium task |

**Evidence that would justify staying on Supabase indefinitely:**
- None of T1 to T7 fire.
- Restore drills pass.
- The direct-client surface stops growing.
- Monthly cost stays under about $200 at 10,000 users.

That is a perfectly respectable outcome. Many products run on Supabase at far larger scale.

---

## Appendix A: evidence index

| Claim | Source |
|---|---|
| No backups, PITR off | `supabase backups list --project-ref taohzhnvaitrpxcyjflq`, 2026-12-04 |
| PG 17.6, eu-west-1, 3 projects in org | `supabase projects list`, 2026-12-04 |
| 52 MB, row counts | `supabase inspect db db-stats` / `table-stats`, 2026-12-04 |
| 71 tables, 66 policies, 126 functions, 64 SECURITY DEFINER, 51 triggers, 8 views, extensions, publication, storage policies, bucket sizes, 6 `auth.users` | `supabase db query --read-only` against `pg_catalog`, `pg_policies`, `storage.*`, 2026-12-04 |
| Anonymous `post-images` INSERT | live `pg_policies` (storage schema) |
| App call sites, channels, bridge | `mobile-app/lib/services/*` (see §2, §4) |
| Backend call sites, sweeps, env | `backend/src/**` (see §4, §6, §13) |
| Dashboard Supabase Auth, 142 queries | `admin-dashboard/{middleware.ts,lib/*,app/**}` |
| Workers | `workers/help24-img/src/policy.js`, `workers/help24-files/src/*` |
| Replay hazard | `docs/migration-ledger-evidence-report.md` |
| Vanilla-PG auth shim | `supabase/tests/trust-safety/replica_schema.sql:15-35` |
| Prices and regions | provider pages read 2026-12-04: supabase.com/pricing, digitalocean.com/pricing/managed-databases, docs.digitalocean.com/products/databases/postgresql/details/pricing/, developers.cloudflare.com/r2/pricing/, render.com/pricing, neon.com/pricing, aiven.io/pricing, ably.com/pricing, pusher.com/channels/pricing |
| Latency | wondernetwork.com/pings/Nairobi (2026-12-04); tracemapper.com/blog/cloud-latency-33-cities |

## Appendix B: proposed staging experiment (not executed)

To turn §14 step 1 into evidence, without touching production:

1. With a read-only role, run `pg_dump` of the live database to an encrypted local file. This needs the user's approval: it is a read, but it copies personal data.
2. Restore it into a local PostgreSQL 17 container with the `auth` shim and the three roles.
3. Run the trust-and-safety SQL suite and the backend's money-path specs against it.
4. Record the restore time, any errors, and the per-table row counts compared with live.
5. Delete the local copy.

This single experiment answers both "can we recover?" and "how portable are we really?".

## Appendix C: observations outside scope

- `posts` has 27 MB of indexes for 85 rows and about 928,000 sequential scans. This is likely trigram-index bloat plus a query that does not use an index. It is cheap to investigate and has nothing to do with hosting.
- The website runs in `fra1` while the dashboard moved to `dub1`. This contradicts the comment in `help24_website/next.config.mjs`.
- 4 dispute tables and the legacy `messages` table are in the realtime publication with no subscribers. That is harmless, but it is churn.
