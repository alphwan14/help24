// Local stand-in for the three services the dashboard talks to, for e2e/run.mjs:
//   /auth/v1/*  Supabase Auth (GoTrue): password + PKCE grants, sessions, the
//               "a password change signs out every OTHER session" rule, and a
//               mailer that renders the REAL recovery template from
//               supabase-auth-emails/html into an outbox.
//   /rest/v1/*  PostgREST — the two tables the admin gate reads.
//   /admin/*    the NestJS arbitration backend: me, session restore, invites.
//
// Faithful where it matters to the flows under test, and deliberately so in
// one place: accepting an invite creates the login and promotes the person by
// email but does NOT link the login to a Help24 identity — exactly like
// backend/src/admin/auth/admin-invites.service.ts. Nothing here talks to
// production.
import { createServer } from "node:http";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createFakeSupport } from "./fake-support.mjs";
import { createFakePayments } from "./fake-payments.mjs";

export async function startFakeStack({ port, siteUrl, redirectAllowList, templatesDir }) {
  const origin = `http://127.0.0.1:${port}`;
  const now = () => Math.floor(Date.now() / 1000);
  const b64 = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");

  const auth = new Map(); // auth id → { id, email, password }
  const sessions = new Map(); // session id → { id, userId, createdAt, amr, refreshToken }
  const people = new Map(); // help24 id → { id, email, role }
  const links = []; // { subject: auth id, help24 }
  const admins = new Map(); // email → { id, email, name, role, active, token }
  const invites = new Map(); // token → { email, role, status, expiresAt }
  const recoveries = new Map(); // emailed token → { userId, challenge, redirectTo, sentAt, used }
  const flows = new Map(); // auth code → { userId, challenge, method }
  // Google sign-in: off until a run switches it on (as in Supabase today), and
  // the Google account the person "chooses" (null = they back out at Google).
  let googleOn = false;
  let googleAccount = null;
  const outbox = [];
  const log = [];
  const restores = new Map();
  // The app's live controls (backend/src/app-config/client-config.ts shape) and
  // what migration 125's admin_set_app_setting would have recorded.
  const appConfig = {
    ops: {
      kill_switches: { payments: true, promotions: true, posting: true, applications: true },
      maintenance: { active: false, message: "" },
      min_version: { soft: "1.0.5", hard: "1.0.4", message: "Update", store_url: "https://help24.co.ke/download" },
      announcement: { id: "", active: false, message: "", url: "" },
    },
    tuning: { payments: { poll_interval_seconds: 5, poll_budget: 24 }, listings: { urgent_window_minutes: 60 } },
  };
  const configHistory = [];
  // Partner portal (migrations 127/128): agents, their logins and invitations,
  // credited members' progress rows, and the admin action log.
  const partnerAgents = new Map(); // id → { id, code, kind, display_name, email, phone, status, created_at }
  const partnerLogins = new Map(); // auth subject → agent id
  const partnerInvites = []; // { agent_id, token_hash, expires_at, used_at }
  const partnerProgress = []; // partner_member_progress rows
  const partnerEvents = []; // { agent_id, action, reason, admin_email, created_at }
  const sha256 = (v) => createHash("sha256").update(v).digest("hex");
  // Provider verifications (migration 135): submissions in memory, the
  // decisions recorded, and stand-in document images served by this stack.
  const verifications = new Map(); // id → row (as GET /admin/verifications/:id returns it, minus files)
  const verificationReviews = []; // { id, decision, reason, admin_email }
  const verificationPeople = new Map(); // user_id → person
  let alertList = []; // what GET /admin/alerts answers; empty unless a run sets it
  let overview = null; // what rpc admin_overview answers; null → PostgREST error, so the page falls back
  let tables = {}; // rows for plain table reads (transactions, promotion_payments…), set by a run
  // Listing type changes (migration 145): the post_type_changes rows, and every
  // admin_reclassify_post call accepted ({ body, admin }).
  const typeChanges = [];
  const reclassifications = [];
  // Security log (migration 146): rows the console inserted.
  const securityEvents = [];

  const recoveryTemplate = readFileSync(join(templatesDir, "recovery.html"), "utf8");
  const recoverySubject = JSON.parse(readFileSync(join(templatesDir, "manifest.json"), "utf8"))
    .find((t) => t.key === "recovery").subject;

  const byEmail = (email) =>
    [...auth.values()].find((u) => u.email.toLowerCase() === String(email ?? "").toLowerCase()) ?? null;
  const personByEmail = (email) =>
    [...people.values()].find((p) => p.email.toLowerCase() === String(email ?? "").toLowerCase()) ?? null;

  const support = createFakeSupport({ personByEmail });
  const payments = createFakePayments();
  const alertEmailSettings = new Map(); // admin email → { frequency, categories }
  const alertEmailTests = []; // admin emails a test alert was sent to

  /** GoTrue's rule: the Site URL's host, or an allow-list entry; otherwise the Site URL itself. */
  function allowedRedirect(candidate) {
    try {
      const u = new URL(candidate);
      const site = new URL(siteUrl);
      if (u.protocol === site.protocol && u.host === site.host) return candidate;
      if (redirectAllowList.includes(candidate)) return candidate;
    } catch {}
    return siteUrl;
  }

  const userJson = (u) => ({
    id: u.id, aud: "authenticated", role: "authenticated", email: u.email,
    identities: [{ id: u.id, identity_id: u.id, user_id: u.id, provider: "email", identity_data: { email: u.email, sub: u.id } }],
    app_metadata: { provider: "email", providers: ["email"] }, user_metadata: {},
    created_at: "2026-06-01T08:00:00Z", last_sign_in_at: new Date().toISOString(),
  });
  function sessionJson(s) {
    const u = auth.get(s.userId);
    const iat = now();
    const claims = { sub: u.id, email: u.email, session_id: s.id, aud: "authenticated", role: "authenticated", aal: "aal1", amr: s.amr, iat, exp: iat + 3600 };
    return {
      access_token: [b64({ alg: "HS256", typ: "JWT" }), b64(claims), Buffer.from("sig").toString("base64url")].join("."),
      token_type: "bearer", expires_in: 3600, expires_at: iat + 3600, refresh_token: s.refreshToken, user: userJson(u),
    };
  }
  // Session limits (lib/session-limits.ts): the next sign-in can be made to
  // look this many seconds old, as if it happened earlier.
  let nextSessionAge = 0;
  function issue(u, method) {
    const at = now() - nextSessionAge;
    nextSessionAge = 0;
    const s = { id: randomUUID(), userId: u.id, createdAt: at, amr: [{ method, timestamp: at }], refreshToken: randomUUID() };
    sessions.set(s.id, s);
    return sessionJson(s);
  }
  function sessionFromToken(token) {
    try {
      const c = JSON.parse(Buffer.from(String(token).split(".")[1], "base64url").toString());
      const s = sessions.get(c.session_id);
      return s && c.exp > now() ? s : null;
    } catch {
      return null;
    }
  }
  const bearer = (req) => /^Bearer (.+)$/.exec(req.headers.authorization ?? "")?.[1] ?? null;
  function setPassword(user, password, keepSessionId) {
    user.password = password;
    for (const [id, s] of sessions) if (s.userId === user.id && id !== keepSessionId) sessions.delete(id);
  }

  /** admin-invites.service.ts → acceptInvite, minus the database. */
  function acceptInvite(token, name, password) {
    const inv = invites.get(token);
    if (!inv) return [404, "Invite not found."];
    if (inv.status === "completed") return [410, "This invitation has already been completed."];
    if (inv.expiresAt < Date.now()) return [410, "This invitation has expired."];
    if (!name || name.trim().length < 2) return [400, "Please provide your full name."];
    if (!password || password.length < 8) return [400, "Password must be at least 8 characters."];
    const existing = byEmail(inv.email);
    if (existing) setPassword(existing, password, null); // admin update: every session ends
    else {
      const id = randomUUID();
      auth.set(id, { id, email: inv.email, password });
    }
    const person = personByEmail(inv.email);
    if (person) person.role = "admin"; // promote an EXISTING person; never create, never link
    const token2 = "arb-" + randomUUID();
    const prior = admins.get(inv.email);
    admins.set(inv.email, { id: prior?.id ?? randomUUID(), email: inv.email, name: name.trim(), role: inv.role, active: true, token: token2 });
    inv.status = "completed";
    return [201, { email: inv.email, role: inv.role, token: token2, notice: "ok" }];
  }

  const server = createServer(async (req, res) => {
    const cors = {
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET,POST,PUT,PATCH,DELETE,OPTIONS",
      "Access-Control-Allow-Headers": req.headers["access-control-request-headers"] ?? "*",
      "Access-Control-Expose-Headers": "X-Supabase-Api-Version, Content-Range",
    };
    if (req.method === "OPTIONS") {
      res.writeHead(204, cors);
      return res.end();
    }
    const url = new URL(req.url, origin);
    let raw = "";
    for await (const c of req) raw += c;
    let body = {};
    try { body = raw ? JSON.parse(raw) : {}; } catch { body = {}; }
    const grant = url.searchParams.get("grant_type");
    log.push({ method: req.method, path: url.pathname + (grant ? `?grant_type=${grant}` : ""), select: url.searchParams.get("select") ?? "", body: raw });

    const send = (status, payload, headers = {}) => {
      res.writeHead(status, { "Content-Type": "application/json", "X-Supabase-Api-Version": "2024-01-01", ...cors, ...headers });
      res.end(payload === undefined ? undefined : JSON.stringify(payload));
    };
    const pgError = (status, message) => send(status, { code: "P0001", message, details: null, hint: null });
    const authFail = (status, code, msg = `fake gotrue: ${code}`, extra = {}) => send(status, { code, msg, ...extra });
    const apiFail = (status, message) => send(status, { statusCode: status, message });
    const redirect = (location) => { res.writeHead(303, { Location: location }); res.end(); };
    const p = url.pathname;

    // ── GoTrue ──────────────────────────────────────────────────────────────
    if (req.method === "GET" && p === "/auth/v1/settings") {
      return send(200, { external: { email: true, google: googleOn }, disable_signup: true });
    }
    // Google Identity Services, played in-process: the script the sign-in page
    // loads, and the signed ID token it gets back (here: the chosen account and
    // the nonce hash, which the id_token grant below checks like GoTrue does).
    if (req.method === "GET" && p === "/gsi/client") {
      res.writeHead(200, { "Content-Type": "text/javascript" });
      return res.end(`window.google = { accounts: { id: {
        initialize(o) { this.o = o; },
        renderButton(el) {
          const b = document.createElement("button");
          b.type = "button"; b.textContent = "Continue with Google";
          b.onclick = () => fetch(${JSON.stringify(origin)} + "/gsi/credential?nonce=" + encodeURIComponent(this.o.nonce))
            .then((r) => r.json()).then((j) => { if (j.credential) this.o.callback({ credential: j.credential }); });
          el.appendChild(b);
        },
      } } };`);
    }
    if (req.method === "GET" && p === "/gsi/credential") {
      res.setHeader("Access-Control-Allow-Origin", "*");
      // No account chosen = the person closed Google's window: no callback at all.
      if (!googleAccount) return send(200, {});
      const token = Buffer.from(JSON.stringify({ email: googleAccount, nonce: url.searchParams.get("nonce") })).toString("base64url");
      return send(200, { credential: token });
    }
    if (req.method === "POST" && p === "/auth/v1/token") {
      if (grant === "password") {
        const u = byEmail(body.email);
        if (!u || u.password !== body.password) return authFail(400, "invalid_credentials", "Invalid login credentials");
        return send(200, issue(u, "password"));
      }
      if (grant === "id_token") {
        // GoTrue's id_token grant: the token's nonce must be SHA-256(raw nonce),
        // and with public sign-ups off an address with no login is refused.
        if (!googleOn || body.provider !== "google") return authFail(400, "validation_failed", "Unsupported provider");
        let claims;
        try { claims = JSON.parse(Buffer.from(String(body.id_token), "base64url").toString()); } catch { return authFail(400, "bad_jwt"); }
        if (createHash("sha256").update(String(body.nonce ?? "")).digest("hex") !== claims.nonce) return authFail(400, "bad_jwt", "Nonces mismatch");
        const u = byEmail(claims.email);
        if (!u) return authFail(422, "signup_disabled", "Signups not allowed for this instance");
        return send(200, issue(u, "oauth"));
      }
      if (grant === "pkce") {
        const f = flows.get(body.auth_code);
        if (!f) return authFail(404, "flow_state_not_found");
        if (createHash("sha256").update(body.code_verifier ?? "").digest("base64url") !== f.challenge) return authFail(400, "bad_code_verifier");
        flows.delete(body.auth_code);
        return send(200, issue(auth.get(f.userId), f.method ?? "recovery"));
      }
      if (grant === "refresh_token") {
        for (const s of sessions.values()) if (s.refreshToken === body.refresh_token) { s.refreshToken = randomUUID(); return send(200, sessionJson(s)); }
        return authFail(400, "refresh_token_not_found");
      }
      return authFail(400, "validation_failed");
    }
    if (p === "/auth/v1/user") {
      const s = sessionFromToken(bearer(req));
      if (!s) return authFail(403, "session_not_found");
      const u = auth.get(s.userId);
      if (req.method === "GET") return send(200, userJson(u));
      if (req.method === "PUT") {
        if (typeof body.password === "string") {
          if (Buffer.byteLength(body.password) > 72) return authFail(400, "validation_failed");
          if (body.password.length < 6) return authFail(422, "weak_password", undefined, { weak_password: { reasons: ["length"] } });
          if (body.password === u.password) return authFail(422, "same_password");
          setPassword(u, body.password, s.id); // GoTrue User.UpdatePassword → LogoutAllExceptMe
        }
        return send(200, userJson(u));
      }
    }
    if (req.method === "POST" && p === "/auth/v1/logout") {
      const s = sessionFromToken(bearer(req));
      if (s) sessions.delete(s.id);
      return send(204);
    }
    if (req.method === "POST" && p === "/auth/v1/recover") {
      const u = byEmail(body.email);
      // Like GoTrue: the same answer whether or not the address has an account.
      if (u) {
        const token = "pkce_" + randomUUID().replace(/-/g, "");
        const redirectTo = allowedRedirect(url.searchParams.get("redirect_to") ?? siteUrl);
        recoveries.set(token, { userId: u.id, challenge: body.code_challenge, redirectTo, sentAt: Date.now(), used: false });
        // The template's link: Help24's callback carrying the token hash, as GoTrue
        // fills {{ .RedirectTo }} and {{ .TokenHash }}. The callback forwards it to /verify.
        const link = `${redirectTo}#${token}`;
        outbox.push({
          to: u.email,
          subject: recoverySubject,
          link,
          token,
          html: recoveryTemplate.replaceAll("{{ .RedirectTo }}", redirectTo).replaceAll("{{ .TokenHash }}", token).replaceAll("{{ .Email }}", u.email),
        });
      }
      return send(200, {});
    }
    if (req.method === "GET" && p === "/auth/v1/verify") {
      // GoTrue's GET /verify for a PKCE token: check it, spend it, and send the
      // browser on with a one-time code. A bad token goes on with an error.
      const redirectTo = allowedRedirect(url.searchParams.get("redirect_to") ?? siteUrl);
      const r = recoveries.get(url.searchParams.get("token") ?? "");
      const target = new URL(redirectTo);
      if (!r || r.used || Date.now() - r.sentAt > 3600_000) {
        target.searchParams.set("error", "access_denied");
        target.searchParams.set("error_code", "otp_expired");
        return redirect(target.href);
      }
      r.used = true;
      const code = randomUUID();
      flows.set(code, { userId: r.userId, challenge: r.challenge, method: "recovery" });
      target.searchParams.set("code", code);
      return redirect(target.href);
    }

    // ── Supabase Auth admin API (service role) ───────────────────────────────
    if (p === "/auth/v1/admin/users" && req.method === "POST") {
      if (byEmail(body.email)) return authFail(422, "email_exists", "A user with this email address has already been registered");
      const id = randomUUID();
      auth.set(id, { id, email: body.email, password: body.password });
      return send(200, userJson(auth.get(id)));
    }
    const adminUser = /^\/auth\/v1\/admin\/users\/([^/]+)$/.exec(p);
    if (adminUser && req.method === "PUT") {
      const u = auth.get(adminUser[1]);
      if (!u) return authFail(404, "user_not_found");
      if (body.password) setPassword(u, body.password, null);
      if (body.email) u.email = body.email;
      return send(200, userJson(u));
    }
    if (adminUser && req.method === "DELETE") {
      auth.delete(adminUser[1]);
      return send(200, {});
    }

    // ── Partner functions (migration 128), as PostgREST RPC ─────────────────
    if (req.method === "POST" && p.startsWith("/rest/v1/rpc/")) {
      const fn = p.slice("/rest/v1/rpc/".length);
      const adminById = (id) => [...admins.values()].find((a) => a.id === id) ?? null;
      const senior = (a) => a && (a.role === "senior_admin" || a.role === "super_admin");
      const log = (agent_id, action, a, reason = null) =>
        partnerEvents.push({ agent_id, action, reason, admin_email: a?.email ?? null, created_at: new Date().toISOString() });
      if (fn === "security_auth_events") {
        // Supabase Auth's log, as migration 146 reads it: one password sign-in each.
        return send(200, [...admins.values()].filter((a) => a.token).map((a) => ({
          id: randomUUID(), occurred_at: new Date(Date.now() - 60e3).toISOString(), auth_id: null,
          email: a.email, action: "login", provider: "email", ip: "197.248.10.20",
        })));
      }
      if (fn === "admin_overview") {
        return overview ? send(200, overview) : pgError(404, "function admin_overview does not exist");
      }
      if (fn === "admin_provider_card_stats") {
        // As migration 137 answers it: a week of card opens for two providers.
        const day = (n) => new Date(Date.now() - n * 86400e3).toISOString().slice(0, 10);
        return send(200, {
          days: body.p_days ?? 30, opens: 14, opens_qr: 9, opens_link: 5, open_app_taps: 4, download_clicks: 21, providers_shared: 2,
          by_day: [6, 5, 4, 3, 2, 1, 0].map((n, i) => ({ day: day(n), opens: [1, 3, 0, 2, 4, 1, 3][i] })).filter((d) => d.opens > 0),
          by_platform: { android: 12, desktop: 2 },
          top_providers: [
            { provider_id: "fbcardprovider0000000000001", name: "Achieng Otieno", profession: "Nanny", opens: 11, qr: 8, open_app: 3, last_at: new Date().toISOString() },
            { provider_id: "fbcardprovider0000000000002", name: "Brian Mwangi", profession: "Tutor", opens: 3, qr: 1, open_app: 1, last_at: new Date(Date.now() - 2 * 86400e3).toISOString() },
          ],
          first_event_at: new Date(Date.now() - 6 * 86400e3).toISOString(),
        });
      }
      if (fn === "admin_create_partner_agent") {
        const a = adminById(body.p_admin_id);
        if (!senior(a)) return pgError(403, "HELP24_PARTNER_FORBIDDEN: adding agents needs a senior admin");
        const id = randomUUID();
        const code = "H24-" + Array.from({ length: 4 }, () => "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"[Math.floor(Math.random() * 32)]).join("");
        partnerAgents.set(id, { id, code, kind: body.p_kind, display_name: body.p_display_name.trim(), email: body.p_email?.trim().toLowerCase() || null, phone: body.p_phone || null, status: "active", created_at: new Date().toISOString() });
        log(id, "created", a);
        return send(200, { id, code });
      }
      if (fn === "admin_issue_partner_invite") {
        const a = adminById(body.p_admin_id);
        if (!senior(a)) return pgError(403, "HELP24_PARTNER_FORBIDDEN: inviting agents needs a senior admin");
        for (const i of partnerInvites) if (i.agent_id === body.p_agent_id && !i.used_at) i.expires_at = new Date().toISOString();
        const expires_at = new Date(Date.now() + 72 * 3600e3).toISOString();
        partnerInvites.push({ agent_id: body.p_agent_id, token_hash: body.p_token_hash, expires_at, used_at: null });
        log(body.p_agent_id, "invite_issued", a);
        return send(200, { expires_at });
      }
      if (fn === "admin_set_partner_status") {
        const a = adminById(body.p_admin_id);
        if (!senior(a)) return pgError(403, "HELP24_PARTNER_FORBIDDEN: suspending agents needs a senior admin");
        const g = partnerAgents.get(body.p_agent_id);
        g.status = body.p_status;
        log(g.id, body.p_status === "suspended" ? "suspended" : "reactivated", a, body.p_reason);
        return send(200, { status: g.status, changed: true });
      }
      if (fn === "admin_reclassify_post") {
        // Migration 145's rules, in the same order and words.
        const a = adminById(body.p_admin_id);
        if (!a || !a.active) return pgError(403, "HELP24_ADMIN_INVALID: the acting admin is unknown or inactive");
        const reason = String(body.p_reason ?? "").trim();
        if (!["request", "offer", "job"].includes(body.p_type)) return pgError(400, "HELP24_RECLASSIFY_INVALID: choose request, offer or job");
        if (reason.length < 5 || reason.length > 500) return pgError(400, "HELP24_RECLASSIFY_INVALID: give a reason, in 5 to 500 characters");
        if (body.p_type === "job" && !["full_time", "part_time", "contract", "temporary"].includes(body.p_employment_type)) {
          return pgError(400, "HELP24_RECLASSIFY_INVALID: a job needs an employment type");
        }
        const post = (tables.posts ?? []).find((r) => r.id === body.p_post_id);
        if (!post) return pgError(400, "HELP24_RECLASSIFY_NOT_FOUND: no such listing");
        if (post.archived_by === "moderation") return pgError(403, "HELP24_RECLASSIFY_REFUSED: this listing was hidden by moderation");
        if (post.status !== "open" || post.selected_provider_id) {
          return pgError(403, "HELP24_RECLASSIFY_REFUSED: this listing already has a provider, so its type stays");
        }
        if (post.type === body.p_type) return pgError(400, `HELP24_RECLASSIFY_REFUSED: it is already a ${body.p_type}`);
        if (body.p_type === "offer" && post.vetting_blocked) {
          return pgError(403, "HELP24_RECLASSIFY_REFUSED: the author needs a Care check to offer this work");
        }
        const from = post.type;
        post.type = body.p_type;
        post.employment_type = body.p_type === "job" ? body.p_employment_type : null;
        typeChanges.push({
          post_id: post.id, from_type: from, to_type: post.type, changed_by_kind: "admin", changed_by: a.id,
          admin_email: a.email, reason, created_at: new Date().toISOString(),
        });
        reclassifications.push({ body, admin: a.email });
        const applications = (tables.applications ?? []).filter((x) => x.post_id === post.id).length;
        return send(200, { post_id: post.id, from_type: from, to_type: post.type, applications });
      }
      const live = (h) => partnerInvites.find((i) => i.token_hash === h && !i.used_at && Date.parse(i.expires_at) > Date.now());
      if (fn === "partner_invite_preview") {
        const i = live(body.p_token_hash);
        const g = i && partnerAgents.get(i.agent_id);
        return send(200, g && g.status === "active" ? { valid: true, email: g.email, name: g.display_name, expires_at: i.expires_at } : { valid: false });
      }
      if (fn === "partner_accept_invite") {
        const i = live(body.p_token_hash);
        if (!i) return pgError(400, "HELP24_PARTNER_INVITE_INVALID: this invitation has expired or was already used — ask Help24 for a new one");
        i.used_at = new Date().toISOString();
        for (const [sub, aid] of partnerLogins) if (aid === i.agent_id) partnerLogins.delete(sub);
        partnerLogins.set(body.p_auth_subject, i.agent_id);
        log(i.agent_id, "login_linked", null);
        return send(200, { agent_id: i.agent_id, email: partnerAgents.get(i.agent_id).email });
      }
      return send(404, { code: "PGRST202", message: `fake: no function ${fn}` });
    }

    // ── PostgREST (service role) ────────────────────────────────────────────
    // The console heartbeat (migration 132): PATCH admin_users ... ilike email.
    if (req.method === "PATCH" && p === "/rest/v1/admin_users") {
      const email = (url.searchParams.get("email") ?? "").replace(/^ilike./, "").toLowerCase();
      const a = admins.get(email);
      if (a && body.last_seen_at) a.lastSeen = body.last_seen_at;
      return send(204);
    }
    if (req.method === "POST" && p === "/rest/v1/security_events") {
      const rows = Array.isArray(body) ? body : [body];
      for (const r of rows) securityEvents.push({ id: randomUUID(), occurred_at: new Date().toISOString(), detail: {}, ...r });
      return send(201, []);
    }
    if (req.method === "GET" && p.startsWith("/rest/v1/")) {
      const table = p.slice("/rest/v1/".length);
      const eq = (k) => url.searchParams.get(k)?.replace(/^eq\./, "");
      if (table === "user_auth_identities") {
        // Honours the `users(role)` embed the gate asks for (lib/admin-identity.ts),
        // as PostgREST does through the help24_user_id → users.id foreign key.
        const embedRole = (url.searchParams.get("select") ?? "").includes("users(");
        return send(200, eq("provider") === "supabase"
          ? links.filter((l) => l.subject === eq("subject")).map((l) => {
              const person = people.get(l.help24);
              return embedRole
                ? { help24_user_id: l.help24, users: person ? { role: person.role, avatar_url: person.photo ?? null, profile_image: null } : null }
                : { help24_user_id: l.help24 };
            })
          : []);
      }
      if (table === "app_settings_history") return send(200, [...configHistory].reverse());
      if (table === "security_events") {
        const kind = eq("actor_kind"), outcome = eq("outcome");
        return send(200, securityEvents.filter((e) => (!kind || e.actor_kind === kind) && (!outcome || e.outcome === outcome)).slice().reverse());
      }
      // A listing page (/dashboard/marketplace/requests/:id) reads its post by
      // id, and its applications and type changes by post_id.
      if (table === "posts" && eq("id")) return send(200, (tables.posts ?? []).filter((r) => r.id === eq("id")));
      if (table === "applications" && eq("post_id")) {
        return send(200, (tables.applications ?? []).filter((r) => r.post_id === eq("post_id")));
      }
      if (table === "post_type_changes") {
        const pid = eq("post_id");
        return send(200, typeChanges.filter((c) => !pid || c.post_id === pid).slice().reverse());
      }
      if (tables[table] && !url.searchParams.has("id")) {
        // List reads only: a lookup by id (the admin gate, a member page) still
        // goes to the handlers below.
        // Rows a run supplied; the earnings reads ask for one page at a time.
        const off = Number(url.searchParams.get("offset") ?? 0), lim = Number(url.searchParams.get("limit") ?? 1000);
        return send(200, tables[table].slice(off, off + lim));
      }
      if (table === "admin_users") {
        // The reset request asks by email and active; Admin Roles asks for every row.
        const email = url.searchParams.get("email")?.replace(/^(eq|ilike)\./, "").replace(/\\(.)/g, "$1").toLowerCase(), active = eq("active");
        const rows = [...admins.values()].filter((a) => (email ? a.email === email : true) && (active ? String(a.active) === active : true));
        return send(200, rows.map((a) => ({ id: a.id, email: a.email, name: a.name, role: a.role, last_seen_at: a.lastSeen ?? null })));
      }
      if (table === "partner_logins") {
        const sub = eq("auth_subject"), aid = eq("agent_id");
        const rows = [...partnerLogins].filter(([s2, a]) => (sub ? s2 === sub : true) && (aid ? a === aid : true));
        return send(200, rows.map(([s2, a]) => ({ auth_subject: s2, agent_id: a, partner_agents: partnerAgents.get(a) ?? null })));
      }
      if (table === "partner_invites") {
        const h = eq("token_hash"), aid = eq("agent_id");
        const rows = partnerInvites.filter((i) => (h ? i.token_hash === h : true) && (aid ? i.agent_id === aid : true));
        return send(200, [...rows].reverse());
      }
      if (table === "partner_agents") {
        const id = eq("id"), em = eq("email");
        return send(200, [...partnerAgents.values()].filter((g) => (id ? g.id === id : true) && (em ? g.email === em : true)).reverse());
      }
      if (table === "partner_member_progress") {
        const aid = eq("agent_id");
        return send(200, partnerProgress.filter((r) => (aid ? r.agent_id === aid : true)));
      }
      if (table === "partner_admin_events") {
        const aid = eq("agent_id");
        return send(200, partnerEvents.filter((e) => e.agent_id === aid).reverse());
      }
      const inIds = /^in\.\((.*)\)$/.exec(url.searchParams.get("id") ?? "");
      if (table === "users" && inIds) {
        const ids = inIds[1].split(",").map((x) => x.replace(/^"|"$/g, ""));
        return send(200, ids.map((id) => people.get(id)).filter(Boolean).map((person) => ({
          id: person.id, name: person.email.split("@")[0] + " Kamau", phone_number: "0712 345 678", phone: null,
        })));
      }
      if (table === "users") {
        // The member page reads the whole row; the gate and overview read role.
        // fcm_tokens carries a recognisable value so a run can prove it never
        // reaches the page.
        const person = people.get(eq("id"));
        return send(200, person ? [{
          id: person.id, role: person.role, email: person.email, name: person.email.split("@")[0],
          phone_number: "0712 345 678", created_at: "2026-06-01T08:00:00Z", last_login: null,
          last_seen: new Date(Date.now() - 3 * 3600e3).toISOString(), is_online: false,
          notifications_enabled: true, fcm_tokens: ["fcm-secret-token-e2e"],
        }] : []);
      }
      return send(200, [], { "Content-Range": "0-0/0" });
    }

    // ── Arbitration backend ─────────────────────────────────────────────────
    const adminByToken = () => [...admins.values()].find((a) => a.token && a.token === bearer(req)) ?? null;
    if (req.method === "GET" && p === "/admin/me") {
      const a = adminByToken();
      return a ? send(200, { id: a.id, email: a.email, name: a.name, role: a.role }) : apiFail(401, "Invalid admin token.");
    }
    if (req.method === "POST" && p === "/admin/session/restore") {
      const s = sessionFromToken(body.accessToken);
      if (!s) return apiFail(401, "Your session could not be verified.");
      const email = auth.get(s.userId).email.toLowerCase();
      if (personByEmail(email)?.role !== "admin") return apiFail(403, "This account does not have admin access.");
      const a = admins.get(email);
      if (!a || !a.active) return apiFail(404, "No admin record found for this account.");
      a.token = "arb-" + randomUUID(); // one live token per admin: minting retires the last
      restores.set(email, (restores.get(email) ?? 0) + 1);
      // As production replies (admin-invites-public.controller.ts): no photo.
      // The service finds one, but the controller has never passed it on, and a
      // fake that did hid exactly that from the account card's tests.
      return send(201, { email: a.email, name: a.name, role: a.role, token: a.token });
    }
    if (p.startsWith("/admin/support/")) {
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      const handled = support.handle({ method: req.method, p, url, body, admin: a, send, apiFail });
      if (handled !== null) return handled;
    }
    if (p.startsWith("/admin/transactions/")) {
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      const handled = payments.handle({ method: req.method, p, body, admin: a, send, apiFail });
      if (handled !== null) return handled;
    }
    if (p === "/admin/alert-emails" || p === "/admin/alert-emails/test") {
      // The admin's own alert email setting (backend admin-alert-emails, migration 141).
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      const KINDS = ["financial", "trust_safety", "support", "marketplace"];
      const mine = alertEmailSettings.get(a.email) ?? { frequency: "instant", categories: [...KINDS] };
      const view = () => ({ ...(alertEmailSettings.get(a.email) ?? mine), email: a.email, available: true });
      if (req.method === "GET" && p === "/admin/alert-emails") return send(200, view());
      if (req.method === "PUT" && p === "/admin/alert-emails") {
        if (!["instant", "daily", "off"].includes(body.frequency)) return apiFail(400, "Choose how often.");
        if (!Array.isArray(body.categories) || body.categories.some((c) => !KINDS.includes(c))) return apiFail(400, "Unknown kind of alert.");
        alertEmailSettings.set(a.email, { frequency: body.frequency, categories: KINDS.filter((k) => body.categories.includes(k)) });
        return send(200, view());
      }
      if (req.method === "POST" && p === "/admin/alert-emails/test") {
        alertEmailTests.push(a.email);
        return send(200, { sent: true, to: a.email });
      }
    }
    if (req.method === "GET" && p === "/admin/alerts") {
      return adminByToken() ? send(200, { generated_at: new Date().toISOString(), alerts: alertList, unavailable: [] }) : apiFail(401, "Invalid admin token.");
    }
    if (req.method === "GET" && p.startsWith("/fake-doc/")) {
      const label = decodeURIComponent(p.slice("/fake-doc/".length));
      res.writeHead(200, { "Content-Type": "image/svg+xml", ...cors });
      return res.end(`<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200"><rect width="320" height="200" fill="#dfe8f2"/><text x="160" y="105" font-size="18" text-anchor="middle" font-family="sans-serif">${label.replace(/[<&]/g, "")}</text></svg>`);
    }
    if (p === "/admin/verifications" || p.startsWith("/admin/verifications/")) {
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      const rest = p.slice("/admin/verifications".length);
      const publicRow = (v) => { const { files, ...row } = v; return { ...row, person: verificationPeople.get(v.user_id) ?? null }; };
      if (req.method === "GET" && rest === "/meta") {
        return send(200, { rejection_reasons: ["The photo is blurred or too dark to read. Please retake it in good light.", "The document has expired. Please send a valid one."], document_labels: {}, review_target_hours: 24 });
      }
      if (req.method === "GET" && rest === "/summary") {
        const pending = [...verifications.values()].filter((v) => v.status === "pending");
        return send(200, { pending: pending.length, oldest_submitted_at: pending.map((v) => v.submitted_at).sort()[0] ?? null, overdue: pending.filter((v) => Date.now() - Date.parse(v.submitted_at) > 24 * 3600e3).length });
      }
      if (req.method === "GET" && rest === "") {
        const status = url.searchParams.get("status") ?? "pending";
        return send(200, { items: [...verifications.values()].filter((v) => v.status === status).map(publicRow) });
      }
      const m = /^\/([0-9a-f-]{36})(\/review)?$/.exec(rest);
      const v = m && verifications.get(m[1]);
      if (!v) return apiFail(404, "No such verification.");
      const idApproved = () => [...verifications.values()].some((x) => x.user_id === v.user_id && x.kind === "id" && x.status === "approved");
      if (req.method === "GET" && !m[2]) {
        return send(200, {
          ...publicRow(v),
          files: v.files.map((role) => ({ role, is_pdf: false, url: `${origin}/fake-doc/${encodeURIComponent(role)}`, error: null })),
          state: { id_verified: idApproved(), care_status: "none", care_expires_at: null },
          history: [...verifications.values()].filter((x) => x.user_id === v.user_id && x.id !== v.id).map((x) => { const { files, ...r } = x; return r; }),
          listings: [{ id: randomUUID(), title: "Evening babysitting in Nyali", category: "Babysitting", status: "open", vetting_label: "not_verified", vetting_hide_at: new Date(Date.now() + 9 * 86400e3).toISOString(), archived_by: null, created_at: "2026-10-01T08:00:00Z", tier: "care" }],
        });
      }
      if (req.method === "POST" && m[2]) {
        if (v.status !== "pending") return apiFail(409, `Someone already decided this one (this submission was already ${v.status}). Refresh to see it.`);
        if (body.decision === "reject" && !String(body.reason ?? "").trim()) return apiFail(400, "Give the provider a reason — it is sent to them.");
        if (body.decision === "approve" && v.kind === "care" && !idApproved()) return apiFail(400, "Approve this provider's ID first.");
        v.status = body.decision === "approve" ? "approved" : "rejected";
        v.reviewed_at = new Date().toISOString();
        v.reviewed_by = a.id;
        v.rejection_reason = body.decision === "reject" ? body.reason.trim() : null;
        verificationReviews.push({ id: v.id, decision: body.decision, reason: body.reason ?? null, admin_email: a.email });
        return send(200, { id: v.id, user_id: v.user_id, kind: v.kind, document_type: v.document_type, status: v.status, expires_at: null, listings_changed: 0 });
      }
      return apiFail(404, "Not found");
    }
    if (req.method === "GET" && p === "/admin/config") {
      return adminByToken() ? send(200, { version: "fake", config: appConfig }) : apiFail(401, "Invalid admin token.");
    }
    if (req.method === "PATCH" && p.startsWith("/admin/config/")) {
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      if (a.role === "support_agent") return apiFail(403, "Insufficient role.");
      const key = decodeURIComponent(p.slice("/admin/config/".length));
      const [, section] = key.split(".");
      if (!(section in appConfig.ops)) return apiFail(400, `Unknown config key '${key}'.`);
      if (String(body.reason ?? "").trim().length < 5) return apiFail(400, "Give a reason for the change, in 5 to 500 characters.");
      const previous = appConfig.ops[section];
      appConfig.ops[section] = { ...previous, ...body.value };
      configHistory.push({
        id: randomUUID(), key, previous_value: previous, new_value: appConfig.ops[section], reason: body.reason.trim(),
        admin_email: a.email, admin_role: a.role, created_at: new Date().toISOString(),
      });
      return send(200, { version: "fake", config: appConfig, recorded: true });
    }
    if (req.method === "GET" && p === "/admin/users") {
      return adminByToken()
        ? send(200, [...admins.values()].map((a) => ({ id: a.id, email: a.email, name: a.name, role: a.role, active: a.active, created_at: "2026-06-01T08:00:00Z", last_login_at: null })))
        : apiFail(401, "Invalid admin token.");
    }
    if (req.method === "POST" && p.startsWith("/admin/users/") && p.endsWith("/reactivate")) {
      const a = adminByToken();
      if (!a) return apiFail(401, "Invalid admin token.");
      if (a.role !== "super_admin") return apiFail(403, "Requires role 'super_admin' or higher.");
      const target = [...admins.values()].find((x) => x.id === p.split("/")[3]);
      if (!target) return apiFail(404, "Admin not found.");
      target.active = true;
      return send(200, { id: target.id, active: true });
    }
    if (req.method === "GET" && p === "/admin/identity/people") {
      if (!adminByToken()) return apiFail(401, "Invalid admin token.");
      const q = (url.searchParams.get("q") ?? "").toLowerCase();
      return send(200, [...people.values()].filter((x) => x.email.includes(q)).map((x) => ({
        id: x.id, name: null, email: x.email, phone_number: null, role: x.role,
        has_dashboard_login: links.some((l) => l.help24 === x.id),
      })));
    }
    if (req.method === "GET" && p === "/admin/invites") return adminByToken() ? send(200, []) : apiFail(401, "Invalid admin token.");
    if (req.method === "GET" && p.startsWith("/admin/invite/")) {
      const inv = invites.get(decodeURIComponent(p.slice("/admin/invite/".length)));
      if (!inv) return apiFail(404, "Invite not found.");
      if (inv.status === "completed") return apiFail(410, "This invitation has already been completed.");
      if (inv.expiresAt < Date.now()) return apiFail(410, "This invitation has expired.");
      return send(200, { email: inv.email, role: inv.role, status: "validated", expires_at: new Date(inv.expiresAt).toISOString() });
    }
    if (req.method === "POST" && p === "/admin/accept-invite") {
      const [status, payload] = acceptInvite(body.token, body.name, body.password);
      return status < 300 ? send(status, payload) : apiFail(status, payload);
    }

    return send(404, { message: `fake: no route for ${req.method} ${p}` });
  });

  await new Promise((resolve) => server.listen(port, "127.0.0.1", resolve));

  return {
    origin, server, log, outbox, restores, admins, appConfig, configHistory,
    /** The support Inbox: fake.support.inbound(...) delivers an email; mailOut is what was sent. */
    support,
    /** The payment page: fake.payments.addAwaitingApproval(...) adds one; `taken` is every action accepted. */
    payments,
    /** Alert email settings per admin email, and every test email requested. */
    alertEmailSettings,
    alertEmailTests,
    /** Alerts for GET /admin/alerts, in the backend's shape (lib/alerts.ts). */
    setAlerts(list) {
      alertList = list;
    },
    /** Rows served for plain GETs of a table, e.g. transactions or promotion_payments. */
    setTable(name, rows) {
      tables[name] = rows;
    },
    /** The admin_overview RPC result (migration 131's shape). */
    setOverview(value) {
      overview = value;
    },
    /** Listing type changes (migration 145) and the reclassify calls accepted. */
    typeChanges,
    reclassifications,
    addAuthUser(email, password) {
      const id = randomUUID();
      auth.set(id, { id, email, password });
      return id;
    },
    addPerson(email, role) {
      const id = "fb" + randomUUID().replace(/-/g, "").slice(0, 26);
      people.set(id, { id, email, role });
      return id;
    },
    /** A person's profile photo (users.avatar_url), shown in the Inbox and the account card. */
    setPhoto(email, url) {
      const person = personByEmail(email);
      if (person) person.photo = url;
    },
    /** The runbook's human step: link a credential to a person. */
    linkByEmail(email) {
      const u = byEmail(email);
      const person = personByEmail(email);
      links.push({ subject: u.id, help24: person.id });
    },
    securityEvents,
    ageNextSession(seconds) { nextSessionAge = seconds; },
    addArbitrationAdmin(email, name, role, active = true) {
      admins.set(email, { id: randomUUID(), email, name, role, active, token: null });
    },
    /** As if this admin restored on another device: the backend before 133 kept one key per admin. */
    retireArbitrationToken(email) {
      admins.get(email).token = "arb-" + randomUUID();
    },
    addInvite(token, email, role, { expired = false } = {}) {
      invites.set(token, { email, role, status: "pending", expiresAt: Date.now() + (expired ? -1 : 7) * 86400e3 });
    },
    /** As if an earlier attempt had succeeded and its response had been lost. */
    acceptOutOfBand: (token, name, password) => acceptInvite(token, name, password),
    inviteStatus: (token) => invites.get(token)?.status,
    setGoogle: (on) => { googleOn = on; },
    chooseGoogleAccount: (email) => { googleAccount = email; },
    authUserCount: () => auth.size,
    isLinked: (email) => links.some((l) => l.subject === byEmail(email)?.id),
    roleOf: (email) => personByEmail(email)?.role,
    idOf: (email) => personByEmail(email)?.id,
    partnerAgentByEmail: (email) => [...partnerAgents.values()].find((g) => g.email === email) ?? null,
    /** As if these members had entered the agent's code (migration 127), with this progress. */
    creditToAgent(agentId, email, over = {}) {
      const joined = Date.now() - 2 * 86400e3;
      partnerProgress.push({
        member_id: personByEmail(email).id, agent_id: agentId, method: "code",
        claimed_at: new Date(joined).toISOString(), joined_at: new Date(joined).toISOString(),
        window_ends_at: new Date(joined + 14 * 86400e3).toISOString(),
        active_days: 0, posts_14d: 0, offers_14d: 0, account_status: "active", ...over,
      });
    },
    partnerEvents,
    verificationReviews,
    verificationStatus: (id) => verifications.get(id)?.status,
    /** A provider who sent documents (submit_provider_verification) `hoursAgo` ago. */
    addVerification({ name, profession, kind, document_type, document_label, files, hoursAgo = 2 }) {
      const userId = `fb_${name.toLowerCase().replace(/\W+/g, "_")}`;
      verificationPeople.set(userId, { id: userId, name, profession, phone_number: "0712 345 678", avatar_url: null, profile_image: null, created_at: "2026-08-01T08:00:00Z" });
      const id = randomUUID();
      verifications.set(id, {
        id, user_id: userId, kind, document_type, document_label, files, file_count: files.length, status: "pending",
        submitted_at: new Date(Date.now() - hoursAgo * 3600e3).toISOString(), reviewed_at: null, reviewed_by: null,
        rejection_reason: null, expires_at: null, files_deleted_at: null,
      });
      return id;
    },
    password: (email) => byEmail(email)?.password,
    credentialCount: (email) => [...auth.values()].filter((u) => u.email.toLowerCase() === email.toLowerCase()).length,
    signInDirect(email, password) {
      const u = byEmail(email);
      return u && u.password === password ? issue(u, "password") : null;
    },
    isLive: (accessToken) => !!sessionFromToken(accessToken),
    expireRecoveryEmails() {
      for (const r of recoveries.values()) r.sentAt -= 2 * 3600_000;
    },
    lastEmailTo: (email) => [...outbox].reverse().find((m) => m.to === email) ?? null,
  };
}
