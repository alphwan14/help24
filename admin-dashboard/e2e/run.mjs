// npm run test:e2e
//
// The admin auth flows end to end: a real Next.js dev server and a real
// browser (Edge or Chrome, headless, driven over CDP — e2e/browser.mjs)
// against e2e/fake-stack.mjs in place of Supabase and the backend. Every
// service URL the app reads is overridden, so NOTHING here reaches production,
// sends a real email or touches a real password.
//
// Needs: a Chromium browser (E2E_BROWSER overrides the search), and ports
// 3101 / 9333 / 54399 free. Artifacts (screenshots, logs) go to e2e/.artifacts.
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { launchBrowser } from "./browser.mjs";
import { startFakeStack } from "./fake-stack.mjs";

const ADMIN = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const ARTIFACTS = join(ADMIN, "e2e", ".artifacts");
const SHOTS = join(ARTIFACTS, "shots");
const FAKE_PORT = 54399, APP_PORT = 3101, CDP_PORT = 9333;
const APP = `http://localhost:${APP_PORT}`;
const CALLBACK = `${APP}/auth/callback`;

const DORA = "dora.deactivated@help24.test";
const ALICE = "alice@help24.test", ALICE_PW1 = "Initial-pass-1", ALICE_PW2 = "Battery-staple-42", ALICE_PW3 = "Recovered-pass-77", ALICE_PW4 = "Settings-link-88";
const BOB = "bob@help24.test", BOB_PW = "Bobs-pass-22";
const CAROL = "carol@help24.test", CAROL_PW = "Carols-pass-3";
const DAVE = "dave@help24.test", DAVE_PW = "Dave-initial-1";
const ERIN = "erin@help24.test", ERIN_OLD = "Erin-old-pass-1", ERIN_PW = "Erin-new-pass-2";
const FRANK = "frank@help24.test", FRANK_OLD = "Frank-old-pass-1", FRANK_PW = "Frank-new-pass-2";
const GINA = "gina@help24.test", GINA_OLD = "Gina-old-pass-1", GINA_PW = "Gina-new-pass-2";
const HANA = "hana@help24.test", HANA_OLD = "Hana-old-pass-1", HANA_PW = "Hana-new-pass-2";
const ZURI = "zuri.limits@help24.test", ZURI_PW = "Zuris-pass-55"; // session limits, at the end
const UMA = "uma@help24.test", UMA_PW = "Umas-pass-55"; // an admin whose login nobody has linked
const SECRETS = ["Partner-pass-31", ALICE_PW1, ALICE_PW2, ALICE_PW3, ALICE_PW4, BOB_PW, CAROL_PW, DAVE_PW, ERIN_OLD, ERIN_PW, FRANK_OLD, FRANK_PW, GINA_OLD, GINA_PW, HANA_OLD, HANA_PW, UMA_PW];

const results = [];
function check(name, ok, detail = "") {
  results.push({ name, ok: !!ok, detail });
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? `  — ${detail}` : ""}`);
}
const note = (text) => console.log(`NOTE  ${text}`);
const section = (title) => console.log(`\n── ${title} ──`);

// Empty, not delete: on Windows a folder something is "in" cannot be removed.
mkdirSync(ARTIFACTS, { recursive: true });
for (const entry of readdirSync(ARTIFACTS)) {
  try { rmSync(join(ARTIFACTS, entry), { recursive: true, force: true }); } catch {}
}
mkdirSync(SHOTS, { recursive: true });

// `next dev` with a custom dist dir rewrites these two tracked files; put them back after.
const restorable = ["tsconfig.json", "next-env.d.ts"].map((f) => [join(ADMIN, f), readFileSync(join(ADMIN, f), "utf8")]);

/* ── the fake stack ─────────────────────────────────────────────────────── */
const fake = await startFakeStack({
  port: FAKE_PORT,
  siteUrl: APP,
  // The partner host's callback too — as in Supabase's Redirect URLs.
  redirectAllowList: [CALLBACK, `http://127.0.0.1:${APP_PORT}/auth/callback`],
  templatesDir: join(ADMIN, "supabase-auth-emails", "html"),
});
const FAKE = fake.origin;
function person(email, password, role, { linked = true, arbitration = null } = {}) {
  if (password) fake.addAuthUser(email, password);
  fake.addPerson(email, role);
  if (password && linked) fake.linkByEmail(email);
  if (arbitration) fake.addArbitrationAdmin(email, arbitration.name, arbitration.role, arbitration.active ?? true);
}
person(ALICE, ALICE_PW1, "admin", { arbitration: { name: "Alice Wanjiru", role: "super_admin" } });
person(BOB, BOB_PW, "admin", { arbitration: { name: "Bob Kamau", role: "senior_admin" } });
person(CAROL, CAROL_PW, "user");
person(UMA, UMA_PW, "admin", { linked: false });
person(DAVE, null, "user"); // uses the app; no dashboard login yet
person(ZURI, ZURI_PW, "admin", { arbitration: { name: "Zuri Chebet", role: "support_agent" } });
for (const [email, old] of [[ERIN, ERIN_OLD], [FRANK, FRANK_OLD], [GINA, GINA_OLD], [HANA, HANA_OLD]]) {
  person(email, old, "admin", { arbitration: { name: email.split("@")[0], role: "support_agent", active: false } });
}
fake.addInvite("inv-dave", DAVE, "support_agent");
fake.addInvite("inv-erin", ERIN, "senior_admin");
fake.addInvite("inv-frank", FRANK, "support_agent");
fake.addInvite("inv-gina", GINA, "support_agent");
fake.addInvite("inv-hana", HANA, "support_agent");
fake.addInvite("inv-expired", "late@help24.test", "support_agent", { expired: true });

/* ── next dev, pointed only at the fake ─────────────────────────────────── */
const serverOutput = [];
const next = spawn(process.execPath, [join(ADMIN, "node_modules/next/dist/bin/next"), "dev", "--port", String(APP_PORT)], {
  cwd: ADMIN,
  env: {
    ...process.env,
    NEXT_PUBLIC_SUPABASE_URL: FAKE,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: "fake-anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "fake-service-key",
    BACKEND_URL: FAKE,
    NEXT_PUBLIC_BACKEND_URL: FAKE,
    // Google Identity Services: the fake serves the script and the ID token.
    NEXT_PUBLIC_GOOGLE_GSI_SRC: `${FAKE}/gsi/client`,
    NEXT_PUBLIC_GOOGLE_CLIENT_ID: "fake-client.apps.googleusercontent.com",
    NEXT_DIST_DIR: ".next-e2e",
    // The partner portal gets its own origin: same server, another host name,
    // so its cookies are separate from the admin's — as on production.
    PARTNER_HOSTS: `127.0.0.1:${APP_PORT}`,
    PARTNER_PORTAL_URL: `http://127.0.0.1:${APP_PORT}`,
    NEXT_TELEMETRY_DISABLED: "1",
  },
  stdio: ["ignore", "pipe", "pipe"],
});
next.stdout.on("data", (d) => serverOutput.push(String(d)));
next.stderr.on("data", (d) => serverOutput.push(String(d)));

let browser = null;
let exitCode = 0;
try {
  for (let i = 0; ; i++) {
    try {
      if ((await fetch(`${APP}/login`, { redirect: "manual" })).status === 200) break;
    } catch {}
    if (i > 240) throw new Error("next dev never became ready");
    await sleep(500);
  }
  browser = await launchBrowser({ profileDir: join(ARTIFACTS, "profile"), port: CDP_PORT });
  const pg = browser.page;
  const { goto, fill, click, clickText, value, waitFor, bodyHas, pathIs, evaluate, send } = pg;
  const shot = (name, full) => pg.shot(join(SHOTS, name), full);
  const S = { cur: 'input[name="current-password"]', neu: 'input[name="new-password"]', conf: 'input[name="confirm-password"]', submit: 'form button[type="submit"]' };
  const authRequestsSince = (n) => fake.log.slice(n).filter((l) => l.path.startsWith("/auth/v1/token") || (l.path === "/auth/v1/user" && l.method === "PUT"));
  const sessionCookies = async () => (await pg.cookies(APP)).filter((c) => /^sb-.+-auth-token(\.\d+)?$/.test(c.name));

  async function signIn(email, password) {
    await goto(`${APP}/login`);
    await waitFor("!!document.querySelector('input[type=email]')", "login form");
    await fill("input[type=email]", email);
    await fill("input[autocomplete=current-password]", password);
    await click("form button[type=submit]");
  }
  // The rail rests as icons and opens on hover, as a person would use it.
  async function openRail() {
    // Away first (a pointer already resting on the rail is not a new hover),
    // and again until it opens: right after a redirect the page may still be
    // hydrating and miss the first hover, as a person's first wiggle would.
    for (let i = 0; i < 12; i++) {
      await send("Input.dispatchMouseEvent", { type: "mouseMoved", x: 700, y: 400 });
      await sleep(50);
      await send("Input.dispatchMouseEvent", { type: "mouseMoved", x: 30, y: 400 });
      await sleep(450);
      const open = await evaluate(`(document.querySelector('nav[aria-label="Console"]')?.getBoundingClientRect().width ?? 0) > 200`);
      if (open) return;
    }
  }
  async function signOut() {
    await openRail();
    await clickText("Sign out", "nav button");
    await waitFor(pathIs("/login"), "sign-out to /login");
  }
  async function requestReset(email) {
    await goto(`${APP}/login?reset=1`);
    await waitFor(bodyHas("Send reset link"), "reset mode");
    await fill("input[type=email]", email);
    await click("form button[type=submit]");
    await waitFor(bodyHas(`sent a reset link to ${email}`), "reset requested");
    // The email leaves after the response (after() in the route): wait for it.
    const before = fake.outbox.length;
    for (let i = 0; i < 40 && fake.outbox.length === before; i++) await sleep(100);
    return fake.lastEmailTo(email);
  }
  async function fillInvite(name, password, confirm = password) {
    const [first, ...rest] = name.split(" ");
    await fill('input[name="first_name"]', first);
    await fill('input[name="last_name"]', rest.join(" "));
    await fill('input[name="password"]', password);
    await fill('input[name="confirm"]', confirm);
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("access control");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(pathIs("/login"), "redirect to /login");
  check("signed out: /dashboard/settings redirects to /login", true);
  await goto(`${APP}/reset-password`);
  await waitFor(bodyHas("This reset link has expired"), "reset page without a session");
  check("signed out: /reset-password offers a new link and shows no form", await evaluate(`!document.querySelector('input[name="new-password"]')`));
  await signIn(CAROL, CAROL_PW);
  await waitFor(bodyHas("Access denied"), "non-admin denial");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`location.pathname === '/login' && location.search.includes('unauthorized')`, "non-admin bounced");
  check("signed-in NON-admin: /dashboard/settings is refused", true);
  await pg.clearCookies();
  // A correct password on a login nobody has linked: refused, and told the truth.
  await signIn(UMA, UMA_PW);
  await waitFor(bodyHas("isn't connected to a Help24 account"), "unlinked login explained");
  check("UNLINKED login: refused with 'not linked yet', not 'no admin privileges'", await evaluate(`!document.body.innerText.includes("does not have admin privileges")`));
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`location.pathname === '/login' && location.search.includes('not-linked')`, "unlinked bounced");
  check("UNLINKED login: /dashboard/settings is refused", true);
  await pg.clearCookies();

  /* ════════════════════════════════════════════════════════════════════ */
  section("settings and changing a password");
  const gateMark = fake.log.length;
  const ALICE_PHOTO = "https://photos.help24.test/alice.jpg";
  fake.setPhoto(ALICE, ALICE_PHOTO);
  await signIn(ALICE, ALICE_PW1);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "admin lands in dashboard");
  // The admin gate resolves link AND role in ONE query (users(role, …) embed); a
  // separate users lookup means a round trip crept back onto every request.
  check("sign-in lands on the overview in one navigation, not via /dashboard",
    await evaluate(`location.pathname`) === "/dashboard/overview", await evaluate(`location.pathname`));
  const gateCalls = fake.log.slice(gateMark);
  // The gate's own query is a ROLE lookup; the overview page reads users for its
  // figures too, which is not the gate.
  const roleLookups = gateCalls.filter((l) => l.path === "/rest/v1/users" && l.select.trim() === "role");
  check("admin gate: identity + role in one round trip, no separate users lookup",
    gateCalls.some((l) => l.path === "/rest/v1/user_auth_identities" && /users\(role[,)]/.test(l.select)) && roleLookups.length === 0,
    `${roleLookups.length} separate role lookups`);
  // The account card's photo. Sign-in's restore reply carries none (as in
  // production), so the identity route looks it up once from the access check.
  // A session an older build marked "none" must be looked up again, not stuck
  // on initials: that is what the owner saw on 2026-12-07.
  {
    const PHOTO = ALICE_PHOTO;
    const photoNow = () => evaluate(`fetch("/api/admin/identity", { cache: "no-store" }).then((r) => r.json()).then((j) => j.avatar_url ?? null)`);
    check("account card: an admin's profile photo reaches the sidebar though sign-in's reply has none", (await photoNow()) === PHOTO, await photoNow());
    await send("Network.setCookie", { name: "h24_admin_photo", value: "none", url: APP, httpOnly: true, path: "/" });
    check("account card: a session marked \"none\" by an older build is looked up again", (await photoNow()) === PHOTO, await photoNow());
    fake.setPhoto(ALICE, null);
  }
  // The sign-in page reaches the dashboard by a client-side navigation too; Sign
  // out must work from there without a page load in between.
  await waitFor(`!document.body.innerText.includes('Opening the console')`, "shell ready", 30000).catch(() => {});
  await openRail();
  await clickText("Sign out", "nav button");
  const loginSignOut = await waitFor(pathIs("/login"), "sign-out after signing in", 20000).then(() => true, () => false);
  check("existing login flow: Sign out works straight after signing in", loginSignOut);
  if (!loginSignOut) await pg.clearCookies();
  // Security log (migration 146): a wrong password on an admin address is
  // recorded; the same on an address nobody uses is not.
  await signIn(ALICE, "not-alices-password-1");
  await waitFor(bodyHas("Invalid email or password."), "wrong password refused");
  await signIn("nobody-here@help24.test", "whatever-password-1");
  await waitFor(bodyHas("Invalid email or password."), "unknown address refused");
  for (let i = 0; i < 20 && !fake.securityEvents.some((e) => e.event === "sign_in.failed"); i++) await sleep(150);
  check("Security log: a failed password attempt on an admin address is recorded, with where it came from",
    fake.securityEvents.some((e) => e.event === "sign_in.failed" && e.actor_email === ALICE && e.outcome === "failure" && e.detail?.method === "password" && e.user_agent),
    JSON.stringify(fake.securityEvents.map((e) => [e.event, e.actor_email])));
  check("Security log: attempts on an address that is not an admin are not recorded",
    !fake.securityEvents.some((e) => e.actor_email === "nobody-here@help24.test"));
  await signIn(ALICE, ALICE_PW1);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "admin lands in dashboard again");
  await goto(`${APP}/dashboard/users/admins`);
  await waitFor(bodyHas("Invite an admin"), "Admin Roles page");
  check("existing route /dashboard/users/admins still renders for a super_admin", true);
  // The console heartbeat has had a chance to land; a reload reads it back.
  for (let i = 0; i < 20 && !fake.admins.get(ALICE).lastSeen; i++) await sleep(250);
  fake.addArbitrationAdmin(DORA, "Dora Deactivated", "support_agent", false);
  await goto(`${APP}/dashboard/users/admins`);
  await waitFor(bodyHas("Invite an admin"), "Admin Roles page again");
  check("Admin Roles: the console heartbeat marks this admin as in the console now",
    !!fake.admins.get(ALICE).lastSeen && (await evaluate(`[...document.querySelectorAll("tr")].some(r => r.innerText.includes(${JSON.stringify(ALICE)}) && r.innerText.includes("In the console now"))`)));
  check("Admin Roles: Account and Activity are separate columns",
    await evaluate(`[...document.querySelectorAll("thead")].some((t) => /activity/i.test(t.textContent) && /account/i.test(t.textContent))`));
  check("Admin Roles: a deactivated admin is not listed", !(await evaluate(`document.body.innerText.includes(${JSON.stringify(DORA)})`)));
  check("Admin Roles: deactivated admins wait behind one small link",
    await evaluate(`[...document.querySelectorAll("button")].some((b) => b.textContent.trim().startsWith("Show deactivated ("))`));
  await evaluate(`[...document.querySelectorAll("button")].find((b) => b.textContent.trim().startsWith("Show deactivated (")).click()`);
  await waitFor(bodyHas(DORA), "deactivated list open");
  await evaluate(`(window.confirm = () => true, [...document.querySelectorAll("li")].find((l) => l.innerText.includes(${JSON.stringify(DORA)})).querySelector("button").click())`);
  const reactivated = await waitFor(`[...document.querySelectorAll("tr")].some((r) => r.innerText.includes(${JSON.stringify(DORA)}))`, "reactivated admin listed", 15000).then(() => true, () => false);
  check("Admin Roles: Reactivate puts the admin back in the list", reactivated && fake.admins.get(DORA).active === true);
  // Another device restores and retires this tab's key. The search must renew
  // it and answer — not "Invalid admin token." until a reload.
  fake.retireArbitrationToken(ALICE);
  const restoresBeforeSearch = fake.restores.get(ALICE) ?? 0;
  await fill('input[aria-label="Search Help24 accounts"]', "alice");
  const searchOk = await waitFor(`[...document.querySelectorAll("li button")].some((b) => b.innerText.includes(${JSON.stringify(ALICE)}))`, "people search answers", 15000).then(() => true, () => false);
  check("Invite an admin: people search renews a key retired by another device",
    searchOk && !(await evaluate(`document.body.innerText.includes("Invalid admin token")`)) && (fake.restores.get(ALICE) ?? 0) === restoresBeforeSearch + 1,
    `restores +${(fake.restores.get(ALICE) ?? 0) - restoresBeforeSearch}`);
  // The security log page, as a super admin.
  check("Security log: signing in records the console opening and how they signed in",
    fake.securityEvents.some((e) => e.event === "console.opened" && e.actor_email === ALICE && e.actor_role === "super_admin" && e.detail?.method === "password"));
  await goto(`${APP}/dashboard/users/security`);
  await waitFor(bodyHas("Times are Nairobi time"), "Security log page");
  check("Security log: shows console openings, failed attempts and Supabase sign-ins in one timeline",
    await evaluate(`${bodyHas("opened the console")} && ${bodyHas("failed to sign in")} && ${bodyHas("signed in with password")} && ${bodyHas("Alice Wanjiru")}`));
  check("Security log: a failed attempt says why and is marked as a failure",
    await evaluate(`[...document.querySelectorAll("li")].some((li) => li.innerText.includes("failed to sign in") && li.querySelector(".bg-critical-500") && li.innerText.includes("Wrong email or password"))`));
  check("Security log: listed in the Users section", await evaluate(`!!document.querySelector('a[href="/dashboard/users/security"]')`));
  await goto(`${APP}/dashboard/users/security?category=failed`);
  const onlyFailures = await waitFor(`location.search.includes("category=failed") && ${bodyHas("failed to sign in")} && !(${bodyHas("opened the console")})`, "Security log, failed only", 15000).then(() => true, () => false);
  check("Security log: Failed attempts shows only failures", onlyFailures);
  check("Security log: no em dash or middle dot in the page",
    !(await evaluate(`/[—·]/.test(document.querySelector("main").innerText)`)));
  await shot("security-log.png");
  await click('nav a[href="/dashboard/settings"]');
  await waitFor(`${pathIs("/dashboard/settings")} && ${bodyHas("Change password")}`, "Settings via sidebar");
  check("sidebar Settings entry navigates to /dashboard/settings", true);
  check("Settings link marks itself current", await evaluate(`document.querySelector('nav a[href="/dashboard/settings"]').getAttribute('aria-current') === 'page'`));
  await waitFor(`!document.body.innerText.includes('Opening the console')`, "shell ready", 30000).catch(() => {});
  const account = await evaluate("document.querySelector('section').innerText");
  check("account card: this admin's name, email, role, sign-in method",
    ["Alice Wanjiru", ALICE, "Super Admin", "Email and password"].every((t) => account.includes(t)));
  check("account card shows no other admin's details", !account.includes(BOB) && !account.includes("Bob Kamau"));
  check("autocomplete: current-password, new-password, new-password",
    await evaluate(`[${JSON.stringify(S.cur)}, ${JSON.stringify(S.neu)}, ${JSON.stringify(S.conf)}].map(s => document.querySelector(s).autocomplete).join() === 'current-password,new-password,new-password'`));
  check("every password input has a label", await evaluate(`[...document.querySelectorAll('form input[type=password]')].every(i => i.labels && i.labels.length === 1)`));
  await shot("1-settings-desktop.png");

  // Email alerts: the admin's own choice, saved on the server; a test goes to their own address.
  check("Email alerts: right away for every kind until the admin chooses",
    await evaluate(`(() => { const s = document.querySelector('[data-testid="alert-emails"]'); return !!s && s.querySelector('input[name="alert-frequency"][value="instant"]').checked && [...s.querySelectorAll('input[name="alert-category"]')].every((c) => c.checked) && ${bodyHas(`An email to ${ALICE}`)}; })()`));
  await click('[data-testid="alert-emails"] input[name="alert-frequency"][value="daily"]');
  await click('[data-testid="alert-emails"] input[name="alert-category"][value="marketplace"]');
  await clickText("Save", '[data-testid="alert-emails"] button');
  await waitFor(`[...document.querySelectorAll('[data-testid="alert-emails"] [role="status"]')].some((p) => p.textContent === "Saved.")`, "alert emails saved", 15000);
  const savedAlerts = fake.alertEmailSettings.get(ALICE);
  check("Email alerts: a morning summary without Marketplace is saved for this admin only",
    savedAlerts?.frequency === "daily" && savedAlerts.categories.join() === "financial,trust_safety,support" && !fake.alertEmailSettings.has(BOB), JSON.stringify(savedAlerts));
  // "Saved." shows before the save's page refresh settles; the buttons stay disabled until then.
  await waitFor(`[...document.querySelectorAll('[data-testid="alert-emails"] button')].every((b) => b.textContent === "Save" ? true : !b.disabled)`, "test button ready", 15000);
  await clickText("Send me a test", '[data-testid="alert-emails"] button');
  await waitFor(bodyHas(`Test email sent to ${ALICE}`), "test alert email", 15000);
  check("Email alerts: a test goes to the admin's own address", fake.alertEmailTests.at(-1) === ALICE);
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`!!document.querySelector('[data-testid="alert-emails"]')`, "settings reloaded", 15000);
  check("Email alerts: the choice is still there after a reload",
    await evaluate(`document.querySelector('input[name="alert-frequency"][value="daily"]').checked && !document.querySelector('input[name="alert-category"][value="marketplace"]').checked`));

  let mark = fake.log.length;
  await click(S.submit);
  await waitFor(`${bodyHas("Enter your current password.")} && ${bodyHas("Enter a new password.")} && ${bodyHas("Re-enter your new password.")}`, "empty-field errors");
  check("empty submit: three field errors, focus on the first", await waitFor(`document.activeElement && document.activeElement.name === 'current-password'`, "focus", 5000).catch(() => false));
  await fill(S.cur, ALICE_PW1);
  await fill(S.neu, "12345678");
  await fill(S.conf, "12345678");
  await click(S.submit);
  await waitFor(bodyHas("Add letters as well as numbers."), "policy error");
  check("password policy: all-digit password refused", true);
  await fill(S.neu, ALICE_PW2);
  await fill(S.conf, ALICE_PW2 + "x");
  await click(S.submit);
  await waitFor(bodyHas("The passwords don't match."), "mismatch error");
  check("mismatched confirmation refused", true);
  check("strength meter + checklist react to typing", await evaluate(`document.body.innerText.includes('Strong') && document.body.innerText.includes('Different from your current password')`));
  await fill(S.neu, ALICE_PW1);
  await fill(S.conf, ALICE_PW1);
  await click(S.submit);
  await waitFor(bodyHas("Your new password must be different from your current one."), "unchanged error");
  check("unchanged password refused", true);
  check("none of the invalid submits reached the auth provider", authRequestsSince(mark).length === 0);

  mark = fake.log.length;
  await fill(S.cur, "Wrong-pass-99");
  await fill(S.neu, ALICE_PW2);
  await fill(S.conf, ALICE_PW2);
  await click(S.submit);
  await waitFor(bodyHas("That isn't your current password."), "wrong-current error");
  check("wrong current password: field error, field cleared", (await value(S.cur)) === "");
  check("wrong current password: password unchanged, no update sent", fake.password(ALICE) === ALICE_PW1 && !fake.log.slice(mark).some((l) => l.method === "PUT"));

  const otherDevice = fake.signInDirect(ALICE, ALICE_PW1);
  const bobDevice = fake.signInDirect(BOB, BOB_PW);
  const arbBefore = await pg.cookie(APP, "h24_admin_token");
  const restoresBefore = fake.restores.get(ALICE) ?? 0;
  await fill(S.cur, ALICE_PW1);
  await fill(S.neu, ALICE_PW2);
  await fill(S.conf, ALICE_PW2);
  await click(S.submit);
  await waitFor(bodyHas("Password changed."), "success message");
  await waitFor(`!document.querySelector(${JSON.stringify(S.submit)}).disabled`, "form idle again");
  check("success: fields cleared and hidden again", await evaluate(`[${JSON.stringify(S.cur)}, ${JSON.stringify(S.neu)}, ${JSON.stringify(S.conf)}].every(s => { const i = document.querySelector(s); return i.value === '' && i.type === 'password'; })`));
  check("provider holds the NEW password", fake.password(ALICE) === ALICE_PW2);
  check("alice's other device signed out by the provider", !fake.isLive(otherDevice.access_token));
  check("bob's password and session untouched", fake.password(BOB) === BOB_PW && fake.isLive(bobDevice.access_token));
  const arbAfter = await pg.cookie(APP, "h24_admin_token");
  check("arbitration token re-minted (old one retired), still httpOnly",
    (fake.restores.get(ALICE) ?? 0) === restoresBefore + 1 && arbAfter && arbBefore && arbAfter.value !== arbBefore.value && arbAfter.httpOnly);
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${pathIs("/dashboard/settings")} && ${bodyHas("Change password")}`, "still signed in after reload");
  check("this browser stays signed in after the change", true);
  await signOut();
  await fill("input[type=email]", ALICE);
  await fill("input[autocomplete=current-password]", ALICE_PW1);
  await click("form button[type=submit]");
  await waitFor(bodyHas("Invalid email or password."), "old password refused");
  check("old password no longer signs in", true);
  await fill("input[autocomplete=current-password]", ALICE_PW2);
  await click("form button[type=submit]");
  await waitFor(`location.pathname.startsWith('/dashboard')`, "new password signs in");
  check("new password signs in", true);

  /* ════════════════════════════════════════════════════════════════════ */
  section("recovering a forgotten password, through the email");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(bodyHas("Change password"), "settings");
  await signOut();
  // Every address gets the same answer: an admin and three non-admins, byte for byte.
  {
    const ask = async (email, ip) => {
      const t = Date.now();
      const r = await fetch(`${APP}/api/admin/password-reset`, { method: "POST", headers: { "Content-Type": "application/json", "x-forwarded-for": ip }, body: JSON.stringify({ email }) });
      return { status: r.status, body: await r.text(), cookies: r.headers.getSetCookie().map((c) => c.split("=")[0]).sort().join(","), ms: Date.now() - t };
    };
    const before = fake.outbox.length;
    const answers = [await ask(ALICE, "203.0.113.1"), await ask("nobody@help24.test", "203.0.113.2"), await ask(CAROL, "203.0.113.3"), await ask(ERIN, "203.0.113.4")];
    const same = answers.every((a) => a.status === 200 && a.body === answers[0].body && a.cookies === answers[0].cookies && a.cookies.includes("code-verifier"));
    check("reset request: an admin, an unknown address, a non-admin login and a deactivated admin get the same status, body and cookie", same, answers.map((a) => `${a.status} ${a.body} [${a.cookies}]`).join(" | "));
    check("reset request: no answer comes back faster than the floor", answers.every((a) => a.ms >= 700), answers.map((a) => a.ms).join("/"));
    for (let i = 0; i < 40 && fake.outbox.length === before; i++) await sleep(100);
    await sleep(500);
    const sent = fake.outbox.slice(before).map((m) => m.to);
    check("reset request: only the admin was emailed", sent.length === 1 && sent[0] === ALICE, sent.join(", "));
  }
  let mail = await requestReset(ALICE);
  check("the reset email links to Help24's own callback, the token after the # (never sent to a server)", mail && mail.link.startsWith(`${CALLBACK}#pkce_`), mail?.link.replace(/#.*/, "#…"));
  check("the email is Help24's template, subject included", mail.subject === "Reset your Help24 password" && mail.html.includes("Reset your password") && !/supabase/i.test(mail.html.replaceAll(mail.link, "")));
  check("the email's button and printed link are Help24's, and the provider's address appears nowhere", mail.html.split(mail.link).length - 1 === 3 && !mail.html.includes(FAKE) && !mail.html.includes("/auth/v1/"));
  // Preview copy only: the logo from this checkout, so rendering it fetches nothing live.
  writeFileSync(join(ARTIFACTS, "reset-email.html"),
    mail.html.replaceAll("https://admin.help24.co.ke/email-logo.png", pathToFileURL(join(ADMIN, "public", "email-logo.png")).href));
  const holder = fake.signInDirect(ALICE, ALICE_PW2);
  const bobBeforeReset = fake.signInDirect(BOB, BOB_PW);
  await goto(mail.link);
  await waitFor(`${pathIs("/reset-password")} && ${bodyHas("Set a new password")}`, "reset form from the emailed link");
  check("email link → /auth/callback → /auth/continue → Supabase verify → /auth/callback → reset form, code gone from the URL", await evaluate(`!location.search.includes('code')`));
  check("the browser handed the token to Supabase's verify",
    fake.log.some((l) => l.path === "/auth/v1/verify"));
  await shot("4-reset-form.png");
  await fill(S.neu, ALICE_PW3);
  await fill(S.conf, ALICE_PW3 + "?");
  await click(S.submit);
  await waitFor(bodyHas("The passwords don't match."), "reset mismatch");
  check("reset: mismatched confirmation refused", fake.password(ALICE) === ALICE_PW2);
  await fill(S.conf, ALICE_PW3);
  await click(S.submit);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "redirect after reset");
  check("reset sets the new password and lands in the dashboard", fake.password(ALICE) === ALICE_PW3);
  check("reset signed out alice's other sessions", !fake.isLive(holder.access_token));
  check("reset left bob alone", fake.password(BOB) === BOB_PW && fake.isLive(bobBeforeReset.access_token));
  // Signed out first: a live recovery session would (rightly) still show the form.
  await goto(`${APP}/dashboard/settings`);
  await waitFor(bodyHas("Change password"), "settings");
  await signOut();
  await goto(mail.link);
  await waitFor(`${pathIs("/reset-password")} && ${bodyHas("This reset link has expired")}`, "reused link");
  check("a reused reset link is refused honestly", await evaluate(`!document.querySelector('input[name="new-password"]')`));

  mail = await requestReset(ALICE);
  fake.expireRecoveryEmails();
  await goto(mail.link);
  await waitFor(bodyHas("This reset link has expired"), "expired link");
  check("an expired reset link is refused honestly", fake.password(ALICE) === ALICE_PW3);
  await shot("5-reset-expired.png");

  await requestReset(ALICE);
  await goto(`${CALLBACK}?code=%25zz-not-a-code&next=https%3A%2F%2Fevil.example%2Fsteal`);
  await waitFor(bodyHas("This reset link has expired"), "malformed code");
  check("a malformed code is refused, and the callback never leaves this origin", await evaluate(`location.origin === ${JSON.stringify(APP)} && location.pathname === '/reset-password'`));

  mail = await requestReset(ALICE);
  await pg.clearCookies(); // as if the email were opened in another browser
  await goto(mail.link);
  await waitFor(bodyHas("Open the link in the browser that asked for it"), "other-browser state");
  check("a link opened in a browser that never asked for it cannot set a password", fake.password(ALICE) === ALICE_PW3);
  await goto(CALLBACK);
  await waitFor(bodyHas("This reset link has expired"), "no-code state");
  check("the callback with no code at all → invalid-link state", true);

  await signIn(ALICE, ALICE_PW3);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "signed in");
  await goto(`${APP}/reset-password`);
  await waitFor(bodyHas("already signed in"), "ordinary-session state");
  check("an ordinary session cannot use /reset-password to skip the current password", await evaluate(`!document.querySelector('input[name="new-password"]')`));
  await goto(`${APP}/dashboard/settings`);
  await waitFor(bodyHas("Email me a reset link"), "settings reset button");
  await clickText("Email me a reset link");
  await waitFor(bodyHas("Reset link sent."), "settings reset sent");
  mail = fake.lastEmailTo(ALICE);
  await goto(mail.link);
  await waitFor(bodyHas("Set a new password"), "reset form from the settings-requested email");
  await fill(S.neu, ALICE_PW4);
  await fill(S.conf, ALICE_PW4);
  await click(S.submit);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "redirect after settings reset");
  check("Settings → 'Email me a reset link' → email → new password", fake.password(ALICE) === ALICE_PW4);

  /* ════════════════════════════════════════════════════════════════════ */
  section("signing in with Google");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(bodyHas("Change password"), "settings");
  await signOut();
  await goto(`${APP}/login`);
  await waitFor("!!document.querySelector('input[type=email]')", "login form");
  await sleep(1000);
  check("Google switched off in Supabase: no Google button", !(await evaluate(bodyHas("Continue with Google"))));
  fake.setGoogle(true);
  // The button must not shift the page when it lands: its space is in the first HTML,
  // and the email box does not move when Google's button replaces the stand-in.
  const firstHtml = await (await fetch(`${APP}/login`)).text();
  check("the Google button's space is reserved in the page's first HTML", firstHtml.includes("gsi-placeholder"));
  await goto(`${APP}/login`);
  await waitFor("!!document.querySelector('#admin-email')", "login form");
  const emailTopBefore = await evaluate("Math.round(document.querySelector('#admin-email').getBoundingClientRect().top)");
  await waitFor(`!!document.querySelector('[data-testid="google-button"] button')`, "Google button drawn", 15000);
  const emailTopAfter = await evaluate("Math.round(document.querySelector('#admin-email').getBoundingClientRect().top)");
  check("the sign-in form does not move when Google's button arrives", emailTopBefore === emailTopAfter, `${emailTopBefore} → ${emailTopAfter}`);
  const googleIn = async (account) => {
    fake.chooseGoogleAccount(account);
    await goto(`${APP}/login`);
    await waitFor(`!!document.querySelector('[data-testid="google-button"] button')`, "Google button", 15000);
    // Google draws its own button (an iframe in production), outside React: click it directly.
    await evaluate(`document.querySelector('[data-testid="google-button"] button').click()`);
  };
  const stillSignedOut = async () => {
    await goto(`${APP}/dashboard/overview`);
    return waitFor(pathIs("/login"), "refused to the sign-in page", 15000).then(() => true, () => false);
  };

  await googleIn(ALICE);
  const googleAdmin = await waitFor(pathIs("/dashboard/overview"), "Google admin lands in the dashboard", 20000).then(() => true, () => false);
  check("an admin's Google account (same email as their admin login) goes straight to the dashboard", googleAdmin);
  check("Google sign-in hands Supabase an ID token with a nonce, and never visits the provider's address",
    fake.log.some((l) => l.path === "/auth/v1/token?grant_type=id_token" && l.body.includes("\"nonce\"")) &&
    !fake.log.some((l) => l.path.startsWith("/auth/v1/authorize")));
  await waitFor(`!document.body.innerText.includes('Opening the console')`, "shell ready", 30000).catch(() => {});
  await signOut();

  const loginsBefore = fake.authUserCount();
  await googleIn("stranger@gmail.test");
  const strangerTold = await waitFor(`${pathIs("/login")} && ${bodyHas("isn't a Help24 admin login")}`, "stranger refused", 15000).then(() => true, () => false);
  check("a Google account with no dashboard login is refused, and no login is created", strangerTold && fake.authUserCount() === loginsBefore);

  await googleIn(CAROL);
  const carolTold = await waitFor(`${pathIs("/login")} && ${bodyHas("isn't a Help24 admin login")}`, "non-admin refused", 15000).then(() => true, () => false);
  check("a dashboard login that is not an admin is refused by the admin check and signed back out", carolTold && (await stillSignedOut()));

  await googleIn(UMA);
  const umaTold = await waitFor(bodyHas("isn't connected to a Help24 account yet"), "unlinked admin told", 15000).then(() => true, () => false);
  check("an admin login not yet linked is told so, and signed back out", umaTold && (await stillSignedOut()));

  await googleIn(null);
  await sleep(1500);
  check("closing Google's window leaves the sign-in page as it was, with no error",
    (await evaluate(pathIs("/login"))) && !(await evaluate("!!document.querySelector('[role=alert]')")));
  await signIn(ALICE, ALICE_PW4);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "signed in again");

  /* ════════════════════════════════════════════════════════════════════ */
  section("invitations");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(bodyHas("Change password"), "settings");
  await signOut();
  await goto(`${APP}/accept-invite?token=nope`);
  await waitFor(bodyHas("Invite not found"), "unknown invite");
  check("unknown invite token → 'Invite not found'", true);
  await goto(`${APP}/accept-invite?token=inv-expired`);
  await waitFor(bodyHas("Invite expired"), "expired invite");
  check("expired invitation → 'Invite expired', no form", await evaluate(`!document.querySelector('input[name="password"]')`));

  // A first-time invitee: the backend creates the login and promotes the
  // person, but linking the login to their identity is a human step.
  await goto(`${APP}/accept-invite?token=inv-dave`);
  await waitFor(bodyHas("Valid invitation"), "dave's invitation");
  check("invite: First name and Last name, each password box with its own Show",
    await evaluate(`!!document.querySelector('input[name="first_name"][autocomplete="given-name"]') && !!document.querySelector('input[name="last_name"][autocomplete="family-name"]') && !document.querySelector('input[name="name"]') && !!document.querySelector('button[aria-label="Show create password"]') && !!document.querySelector('button[aria-label="Show confirm password"]')`));
  await click('button[aria-label="Show confirm password"]');
  check("invite: Show on the confirm box reveals that box only",
    await evaluate(`document.querySelector('input[name="confirm"]').type === 'text' && document.querySelector('input[name="password"]').type === 'password'`));
  await click('button[aria-label="Hide confirm password"]');
  await fill('input[name="password"]', "12345678");
  check("invite: the app's password checker: digits only reads Too weak, with the checklist",
    await evaluate(`${bodyHas("Too weak")} && ${bodyHas("Not only numbers")}`));
  await fill('input[name="password"]', "Kilimanjaro-2026");
  check("invite: a long mixed password reads Strong", await evaluate(bodyHas("Strong")));
  check("invite: the page wears the Help24 mark, like sign-in", await evaluate(`!!document.querySelector('[aria-label="Help24"]') && ${bodyHas("Accept your invitation")}`));
  await shot("5-invite-form.png", true);
  await fillInvite("Dave Otieno", DAVE_PW, DAVE_PW + "!");
  await click("form button[type=submit]");
  await waitFor(bodyHas("Passwords do not match."), "invite mismatch");
  check("invite: mismatched passwords refused before anything is created", fake.credentialCount(DAVE) === 0 && fake.inviteStatus("inv-dave") === "pending");
  await fillInvite("Dave Otieno", DAVE_PW);
  await click("form button[type=submit]");
  await waitFor(`location.pathname === '/login' && location.search.includes('invite-pending')`, "first-time invitee outcome", 120000);
  await waitFor(bodyHas("A super admin still has to finish activating"), "pending message");
  check("first-time invitee: password set, told activation is pending — never 'Invite already completed'",
    fake.password(DAVE) === DAVE_PW && fake.roleOf(DAVE) === "admin" && !fake.isLinked(DAVE));
  check("invite: the two name boxes reach the backend as one full name", fake.admins.get(DAVE)?.name === "Dave Otieno", fake.admins.get(DAVE)?.name);
  check("first-time invitee is left with no session and no arbitration token",
    (await sessionCookies()).length === 0 && !(await pg.cookie(APP, "h24_admin_token")));
  await shot("6-invite-pending.png");
  await goto(`${APP}/accept-invite?token=inv-dave`);
  await waitFor(bodyHas("Invite already completed"), "consumed invite, signed out");
  check("a consumed invitation cannot be used again", await evaluate(`!document.querySelector('input[name="password"]')`));
  await signIn(CAROL, CAROL_PW);
  await waitFor(bodyHas("Access denied"), "carol signed in");
  await goto(`${APP}/accept-invite?token=inv-dave`);
  await waitFor(bodyHas("Invite already completed"), "consumed invite, non-admin");
  check("a signed-in NON-admin opening a used invitation is not let in", await evaluate(pathIs("/accept-invite")));
  await pg.clearCookies();
  fake.linkByEmail(DAVE); // the runbook's §1 step, done by a super admin
  await signIn(DAVE, DAVE_PW);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "dave signs in once linked");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${bodyHas("Dave Otieno")} && ${bodyHas("Support Agent")}`, "dave's settings");
  check("once linked, the invitee signs in with the password they chose and sees their own account", true);
  await goto(`${APP}/accept-invite?token=inv-dave`);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "signed-in admin past a used invitation");
  check("a signed-in admin re-opening their used invitation is taken to the dashboard", true);
  await signOut();

  // A re-invited admin whose login is already linked: straight in.
  await goto(`${APP}/accept-invite?token=inv-erin`);
  await waitFor(bodyHas("Valid invitation"), "erin's invitation");
  await fillInvite("Erin Achieng", ERIN_PW);
  await click("form button[type=submit]");
  await waitFor(`location.pathname.startsWith('/dashboard')`, "erin lands in the dashboard", 120000);
  check("valid invitation → password set → signed in → dashboard, with no manual sign-in", fake.password(ERIN) === ERIN_PW);
  check("…pre-connected: the arbitration cookie arrived with the redirect, httpOnly", (await pg.cookie(APP, "h24_admin_token"))?.httpOnly === true);
  // Straight from the action's redirect, no page load in between: the
  // dashboard must be fully usable — server actions included.
  await signOut();
  check("right after accepting, Sign out works (later server actions are not stalled)", true);
  await signIn(ERIN, ERIN_PW);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "erin signs back in");
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${bodyHas("Erin Achieng")} && ${bodyHas("Senior Admin")}`, "erin's settings");
  check("the invitee's Settings shows their own name and invited role", true);
  await goto(`${APP}/accept-invite?token=inv-erin`);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "refresh after accepting");
  check("refreshing the invitation right after accepting goes to the dashboard, not an error", true);
  await signOut();

  // Double submit: two submissions of the same form in the same instant.
  await goto(`${APP}/accept-invite?token=inv-frank`);
  await waitFor(bodyHas("Valid invitation"), "frank's invitation");
  await fillInvite("Frank Mwangi", FRANK_PW);
  const postsBefore = pg.requests.length;
  await evaluate("(() => { const f = document.querySelector('form'); f.requestSubmit(); f.requestSubmit(); return true; })()");
  await waitFor(`location.pathname.startsWith('/dashboard')`, "double submit resolves", 120000);
  check("double submit: one login, one admin record, invitation consumed once, dashboard reached",
    fake.credentialCount(FRANK) === 1 && fake.inviteStatus("inv-frank") === "completed" && fake.password(FRANK) === FRANK_PW &&
      [...fake.admins.values()].filter((a) => a.email === FRANK).length === 1);
  check("…and the second submission never left the browser",
    pg.requests.slice(postsBefore).filter((r) => r.method === "POST" && r.url.startsWith(`${APP}/accept-invite`)).length === 1);
  await signOut(); // a queued duplicate would have stalled every server action after it, this one included

  // Retry after a lost response: the backend already accepted it.
  await goto(`${APP}/accept-invite?token=inv-gina`);
  await waitFor(bodyHas("Valid invitation"), "gina's invitation");
  fake.acceptOutOfBand("inv-gina", "Gina Njeri", GINA_PW);
  await fillInvite("Gina Njeri", GINA_PW);
  await click("form button[type=submit]");
  await waitFor(`location.pathname.startsWith('/dashboard')`, "retry with the password that was set", 120000);
  check("retry of an acceptance that already went through: signed straight in", fake.credentialCount(GINA) === 1);
  await signOut();
  await goto(`${APP}/accept-invite?token=inv-hana`);
  await waitFor(bodyHas("Valid invitation"), "hana's invitation");
  fake.acceptOutOfBand("inv-hana", "Hana Wairimu", HANA_PW);
  await fillInvite("Hana Wairimu", "Not-what-was-set-1");
  await click("form button[type=submit]");
  await waitFor(bodyHas("Invite already completed"), "retry with another password");
  check("retry with a different password: honest error, no session, password unchanged",
    (await sessionCookies()).length === 0 && fake.password(HANA) === HANA_PW && (await evaluate(pathIs("/accept-invite"))));
  // The retry may only try the address the server signed for this invitation.
  await goto(`${APP}/accept-invite?token=inv-hana`);
  await waitFor(bodyHas("Invite already completed"), "hana's used invitation");
  fake.addInvite("inv-ivy", "ivy@help24.test", "support_agent");
  await goto(`${APP}/accept-invite?token=inv-ivy`);
  await waitFor(bodyHas("Valid invitation"), "ivy's invitation");
  fake.acceptOutOfBand("inv-ivy", "Ivy Chebet", "Ivy-chosen-pass-1");
  mark = fake.log.length;
  await evaluate(`(() => { document.querySelector('input[name="email"]').value = ${JSON.stringify(CAROL)}; return true; })()`);
  await fillInvite("Ivy Chebet", CAROL_PW);
  await click("form button[type=submit]");
  await waitFor(bodyHas("Invite already completed"), "tampered retry");
  check("a retry with a tampered address never even attempts that sign-in",
    !fake.log.slice(mark).some((l) => l.path === "/auth/v1/token?grant_type=password" && l.body.includes(CAROL)) && (await sessionCookies()).length === 0);

  const crossSite = await fetch(`${APP}/accept-invite/submit`, { method: "POST", redirect: "manual", headers: { Origin: "https://evil.example", "Content-Type": "application/x-www-form-urlencoded" }, body: "token=inv-dave&name=Eve&password=Evil-pass-123&confirm=Evil-pass-123" });
  check("a cross-site POST to the invitation endpoint is refused", crossSite.status === 403);
  const bogus = await fetch(`${APP}/accept-invite/submit`, { method: "POST", redirect: "manual", headers: { Origin: APP, "Content-Type": "application/x-www-form-urlencoded" }, body: "token=nope&name=Eve&password=Evil-pass-123&confirm=Evil-pass-123" });
  check("an unknown token: 303 back to the form with a code, not text", bogus.status === 303 && (bogus.headers.get("location") ?? "").endsWith("/accept-invite?token=nope&error=invitation"), bogus.headers.get("location"));
  await goto(`${APP}/accept-invite?token=inv-hana&error=${encodeURIComponent("Call +254700000000 to verify")}`);
  check("words typed into ?error= never reach the page", !(await evaluate(bodyHas("Call +254700000000"))));

  /* ════════════════════════════════════════════════════════════════════ */
  section("screens");
  await signIn(ALICE, ALICE_PW4);
  await waitFor(`location.pathname.startsWith('/dashboard')`, "signed in");

  /* ════════════════════════════════════════════════════════════════════ */
  section("app controls");
  {
    const F = 'section[aria-label="Features"]';
    await goto(`${APP}/dashboard/operations/controls`);
    await waitFor(`${bodyHas("Change history")} && !!document.querySelector('${F}')`, "app controls");
    check("App controls shows the four controls and the live values",
      await evaluate(`["Features", "App version", "Maintenance banner", "Announcement"].every(t => !!document.querySelector('section[aria-label="' + t + '"]')) && document.querySelector('input[name="soft"]').value === "1.0.5"`));
    check("the sidebar carries App Controls", await evaluate(`!!document.querySelector('nav a[href="/dashboard/operations/controls"]')`));

    await click(`${F} button[aria-label="Payments"]`);
    await waitFor(`!document.querySelector('${F} .btn-primary').disabled`, "review enabled");
    check("nothing is sent by flipping a switch", !fake.log.some((l) => l.method === "PATCH" && l.path.startsWith("/admin/config")));
    await click(`${F} .btn-primary`);
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "confirm dialog");
    const dialog = await evaluate(`document.querySelector('[role="dialog"]').innerText`);
    check("confirm names exactly what changes and what it stops",
      dialog.includes("Payments: on → off") && dialog.includes("Nobody can start an M-Pesa payment") && !dialog.includes("Posting:"), dialog.slice(0, 200));
    check("confirm is refused without a reason", await evaluate(`[...document.querySelectorAll('[role="dialog"] button')].find(b => b.textContent.includes("Confirm")).disabled`));
    await fill('[role="dialog"] textarea', "M-Pesa callbacks failing");
    await shot("8-app-controls-confirm.png");
    await clickText("Confirm change");
    await waitFor(`!document.querySelector('[role="dialog"]') && ${bodyHas("1 off")}`, "saved", 15000);
    const write = fake.log.filter((l) => l.method === "PATCH" && l.path.startsWith("/admin/config")).at(-1);
    const sent = JSON.parse(write?.body || "{}");
    check("one PATCH /admin/config/ops.kill_switches with the value and the reason",
      write?.path === "/admin/config/ops.kill_switches" && sent.value?.payments === false && sent.reason === "M-Pesa callbacks failing", write?.body);
    check("the backend now serves payments off", fake.appConfig.ops.kill_switches.payments === false);
    const last = fake.configHistory.at(-1);
    check("the change is recorded with who and why", last?.admin_email === ALICE && last?.reason === "M-Pesa callbacks failing");
    check("the change history starts folded, with a summary line",
      await evaluate(`(() => { const d = document.querySelector('section[aria-label="Change history"] details'); return !!d && !d.open && /1 change|changes, latest/.test(d.querySelector('summary').innerText); })()`));
    check("the history on the page reads the change back",
      await evaluate(`(() => { const d = document.querySelector('section[aria-label="Change history"] details'); d.open = true; return d.closest('section').innerText.includes("Payments: on → off"); })()`));

    await shot("9-app-controls.png", true);
    await fill('input[name="hard"]', "1.0.6");
    check("a required version above the suggested one is refused before review",
      await evaluate(`${bodyHas("cannot be higher than the suggested one")} && document.querySelector('section[aria-label="App version"] .btn-primary').disabled`));
    check("no other write went out", fake.log.filter((l) => l.method === "PATCH" && l.path.startsWith("/admin/config")).length === 1);
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("payment page");
  {
    const pay = fake.payments.addAwaitingApproval({ title: "Fix the kitchen sink", clientId: fake.idOf(DAVE), providerId: fake.idOf(CAROL) });
    const PAGE = `/dashboard/payments/${pay.id}`;
    fake.setTable("transactions", [pay.row]);
    await goto(`${APP}/dashboard/payments`);
    await waitFor(`!!document.querySelector('a[href="${PAGE}"]')`, "payments list");
    check("Payments list: a row opens its payment, says who paid and the status in words",
      await evaluate(`${bodyHas("dave Kamau")} && ${bodyHas("Held by Help24")} && !document.querySelector('[data-testid="payments-list"]').innerText.includes("payout_pending")`));
    await click(`a[href="${PAGE}"]`);
    await waitFor(`${pathIs(PAGE)} && ${bodyHas("What happened")}`, "payment page", 30000);
    await waitFor(`!document.body.innerText.includes('Opening the console')`, "console ready", 30000).catch(() => {});
    check("payment page: the money's state in words, the job, and both people with a number to call",
      await evaluate(`${bodyHas("Payment protected")} && ${bodyHas("held safely by Help24")} && ${bodyHas("Fix the kitchen sink")} && ${bodyHas("Waiting for the client to approve")} && document.querySelectorAll('a[href="tel:+254712345678"]').length === 2`));
    check("payment page: the story in order",
      await evaluate(`(() => { const t = [...document.querySelectorAll("ol li")].map((l) => l.innerText); const i = (s) => t.findIndex((x) => x.includes(s)); return i("Request posted") === 0 && i("Request posted") < i("KES 2,545 paid") && i("KES 2,545 paid") < i("Provider marked the job as done"); })()`));
    const offered = () => evaluate(`JSON.stringify([...document.querySelectorAll("section button")].filter((b) => !b.closest('[role="dialog"]')).map((b) => b.textContent.trim()))`);
    check("payment page: only the actions that fit are offered", (await offered()) === JSON.stringify(["Approve completion now", "Open a dispute"]), await offered());
    await shot("19-payment-page.png", true);

    await clickText("Approve completion now");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "approve dialog");
    check("approving says what will happen and is refused without a reason",
      await evaluate(`document.querySelector('[role="dialog"]').innerText.includes("starts the payout to the provider") && [...document.querySelectorAll('[role="dialog"] button')].find((b) => b.textContent.includes("Approve and pay")).disabled`));
    await fill('[role="dialog"] textarea', "Client confirmed by phone that the sink works");
    await clickText("Approve and pay the provider");
    await waitFor(`!document.querySelector('[role="dialog"]') && ${bodyHas("Approved. The payout to the provider has started.")}`, "approved", 15000);
    const approved = fake.payments.taken.at(-1);
    check("one approve request, with the reason, as the signed-in admin",
      approved?.action === "approve_completion" && approved.body.reason === "Client confirmed by phone that the sink works" && approved.admin === ALICE && fake.payments.taken.length === 1, JSON.stringify(approved));
    await waitFor(`${bodyHas("Payout processing")} && ${bodyHas("Admin approved the finished work")}`, "page refreshed", 15000);
    check("the page reads it back: who did it and why, and the actions move on",
      (await evaluate(`${bodyHas(`By ${ALICE} (super_admin)`)} && ${bodyHas("Work approved by Help24")}`)) && (await offered()) === JSON.stringify(["Check with M-Pesa", "Open a dispute"]), await offered());

    await clickText("Open a dispute");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "dispute dialog");
    await fill('[role="dialog"] textarea', "Provider says the client stopped answering");
    check("a dispute needs to know who it is for", await evaluate(`[...document.querySelectorAll('[role="dialog"] button')].find((b) => b.textContent === "Open the dispute").disabled`));
    await click('[role="dialog"] input[name="party"][value="provider"]');
    await clickText("Open the dispute");
    await waitFor(`!document.querySelector('[role="dialog"]') && ${bodyHas("Dispute opened.")}`, "dispute opened", 15000);
    const opened = fake.payments.taken.at(-1);
    check("the dispute is opened for the provider, with the reason, and the page links to it",
      opened?.action === "open_dispute" && opened.body.raised_by === "provider" && opened.body.reason === "Provider says the client stopped answering" &&
        (await evaluate(`!!document.querySelector('a[href^="/dashboard/disputes/"]')`)), JSON.stringify(opened));
    await waitFor(bodyHas("Dispute opened by Help24 for the provider"), "dispute in the story", 15000);
    check("with a dispute open, no money action is offered", (await offered()) === JSON.stringify(["Check with M-Pesa"]), await offered());

    await goto(`${APP}/dashboard/payments/00000000-0000-4000-8000-000000000000`);
    check("an unknown payment shows the not-found page, not an error or an empty payment",
      await waitFor(`${bodyHas("This page doesn't exist")} && !(${bodyHas("What happened")})`, "not found", 15000).then(() => true, () => false),
      await evaluate("document.body.innerText.slice(0, 160)"));
    await goto(`${APP}/dashboard/payments/not-a-payment`);
    check("a malformed payment id is not-found too, without asking the backend",
      (await waitFor(bodyHas("This page doesn't exist"), "not found", 15000).then(() => true, () => false)) &&
        !fake.log.some((l) => l.path === "/admin/transactions/not-a-payment"));
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("support inbox");
  {
    // Mail to support@, as workers/help24-mail would hand it to the backend.
    const conv = fake.support.inbound({ from: DAVE, name: "Dave Kamau", subject: "Payout not received", text: "Hello, my payout has not arrived.", verified: false, attachments: 1 });
    await goto(`${APP}/dashboard/inbox`);
    await waitFor(`!!document.querySelector('[data-testid="inbox-list"]') && ${bodyHas("Payout not received")}`, "inbox list");
    await waitFor(`!document.body.innerText.includes('Opening the console')`, "console ready", 30000).catch(() => {});
    await shot("17-inbox-list.png", true);
    check("the Inbox is in the sidebar", await evaluate(`!!document.querySelector('nav a[href="/dashboard/inbox"]')`));
    check("new mail opens under Needs reply: sender, subject, reference and the start of the message",
      await evaluate(`(() => { const t = document.querySelector('[data-testid="inbox-list"]').innerText; return t.includes("Dave Kamau") && t.includes("Payout not received") && t.includes(${JSON.stringify(conv.ref)}) && t.includes("my payout has not arrived"); })()`));
    await goto(`${APP}/dashboard/inbox/${conv.id}`);
    await waitFor(`!!document.querySelector('[data-testid="composer"]')`, "thread");
    check("the thread warns that the sender is not verified and names the attachment", await evaluate(`${bodyHas("Sender not verified")} && ${bodyHas("1 attachment")}`));
    check("the Help24 account behind the address is shown, with its member page", await evaluate(`!!document.querySelector('[data-testid="member-panel"] a[href^="/dashboard/users/"]')`));
    await waitFor(`!document.body.innerText.includes('Opening the console')`, "console ready", 30000).catch(() => {});
    await shot("18-inbox-thread.png", true);

    await fill("#composer-text", "Your payout went out this morning.");
    await clickText("Send reply");
    await waitFor(`${bodyHas("Waiting on member")} && ${bodyHas("Emailed")}`, "reply sent", 15000);
    const out = fake.support.mailOut.at(-1);
    check("a reply is emailed to the member, signed Help24 Support, with the reference in the subject",
      !!out && out.to === DAVE && out.subject.includes(`[${conv.ref}]`) && out.text.endsWith("Help24 Support\nhelp24.co.ke"), out?.subject);
    check("the team sees which admin wrote it; the email does not say", (await evaluate(bodyHas("written by"))) && !/alice/i.test(out.text));

    const sentBefore = fake.support.mailOut.length;
    await clickText("Internal note", '[role="tab"]');
    await fill("#composer-text", "Checked the B2C log first.");
    await clickText("Add note");
    await waitFor(bodyHas("Checked the B2C log first."), "note shown", 15000);
    check("an internal note is shown to staff and never emailed", fake.support.mailOut.length === sentBefore && (await evaluate(bodyHas("Only staff can see it"))));

    fake.support.setMailDown(true);
    await clickText("Reply", '[role="tab"]');
    await fill("#composer-text", "One more thing.");
    await clickText("Send reply");
    await waitFor(bodyHas("Not sent"), "not sent shown", 15000);
    check("a reply that could not be emailed is kept and marked Not sent, and the thread needs a reply again",
      await evaluate(`${bodyHas("RESEND_API_KEY")} && document.querySelector('[data-testid="thread-status"]').textContent === "Needs reply"`));
    fake.support.setMailDown(false);
    await clickText("Try again");
    await waitFor(`!(${bodyHas("Not sent")})`, "retried", 15000);
    check("Try again sends it", fake.support.mailOut.length === sentBefore + 1);

    await clickText("Close");
    await waitFor(`document.querySelector('[data-testid="thread-status"]').textContent === "Closed"`, "closed", 15000);
    check("a conversation can be closed", fake.support.conversations.find((c) => c.id === conv.id).status === "closed");

    await goto(`${APP}/dashboard/inbox/new?email=${encodeURIComponent(DAVE)}`);
    await waitFor(`document.querySelector('#new-email')?.value === ${JSON.stringify(DAVE)}`, "new message form");
    await fill("#new-subject", "About your verification");
    await fill("#new-body", "Please send your ID again.");
    await clickText("Send");
    await waitFor(`location.pathname.startsWith("/dashboard/inbox/") && ${bodyHas("About your verification")} && ${bodyHas("Emailed")}`, "started conversation", 15000);
    check("staff can write first: the email goes out and the conversation opens", fake.support.mailOut.at(-1).subject.startsWith("Re: About your verification"));

    // security@ is its own inbox: never in the support view, answered as Help24 Security.
    const sec = fake.support.inbound({ from: DAVE, name: "Dave Kamau", to: "security@help24.co.ke", subject: "Odd reset email", text: "I got a reset email I did not ask for." });
    await goto(`${APP}/dashboard/inbox`);
    await waitFor(`!!document.querySelector('[data-testid="inbox-status-filters"]') && !!document.querySelector('[data-testid="security-open"]')`, "inbox with security count", 15000);
    check("answered and closed conversations stay in the Inbox, each showing where it stands",
      await evaluate(`(() => { const rows = [...document.querySelectorAll('[data-testid="inbox-list"] li')]; const payout = rows.find((r) => r.innerText.includes("Payout not received")); const started = rows.find((r) => r.innerText.includes("About your verification")); return !!payout && payout.querySelector('[data-testid="row-status"]').textContent === "Closed" && !!started && started.querySelector('[data-testid="row-status"]').textContent === "Waiting on member"; })()`));
    check("security@ mail stays out of the support view, which shows a Security count instead",
      !(await evaluate(bodyHas("Odd reset email"))) && (await evaluate(`document.querySelector('[data-testid="security-open"]').textContent === "1"`)));
    await goto(`${APP}/dashboard/inbox?label=security`);
    await waitFor(bodyHas("Odd reset email"), "security inbox", 15000);
    check("the Security view lists it on its own", !(await evaluate(bodyHas("About your verification"))));
    await goto(`${APP}/dashboard/inbox/${sec.id}`);
    await waitFor(`!!document.querySelector('[data-testid="composer"]') && ${bodyHas("from security@help24.co.ke, signed Help24 Security")}`, "security thread", 15000);
    await fill("#composer-text", "Thanks for telling us. Nothing was changed on your account.");
    await clickText("Send reply");
    await waitFor(`${bodyHas("Waiting on member")} && ${bodyHas("Emailed")}`, "security reply sent", 15000);
    const secOut = fake.support.mailOut.at(-1);
    check("a security reply is emailed from security@, signed Help24 Security",
      secOut.from === "Help24 Security <security@help24.co.ke>" && secOut.text.endsWith("Help24 Security\nhelp24.co.ke"), secOut.from);

    // Writing first: the admin chooses who it comes from; the Security view starts it as Security.
    await goto(`${APP}/dashboard/inbox?label=security`);
    await waitFor(`!!document.querySelector('[data-testid="security-new"]')`, "security new link", 15000);
    await click('[data-testid="security-new"]');
    await waitFor(`!!document.querySelector('input[name="new-from"][value="security"]')?.checked && ${bodyHas("Sent from security@help24.co.ke, signed Help24 Security")}`, "new message as security", 15000);
    check("New message from the Security view starts as Help24 Security", true);
    await click('input[name="new-from"][value="support"]');
    await waitFor(bodyHas("Sent from support@help24.co.ke, signed Help24 Support"), "switched to support", 5000);
    await click('input[name="new-from"][value="security"]');
    await fill("#new-email", DAVE);
    await fill("#new-subject", "A sign-in we did not expect");
    await fill("#new-body", "Was this you?");
    await clickText("Send");
    await waitFor(`location.pathname.startsWith("/dashboard/inbox/") && ${bodyHas("A sign-in we did not expect")} && ${bodyHas("Emailed")}`, "security conversation started", 15000);
    const started = fake.support.mailOut.at(-1);
    const startedConv = fake.support.conversations.at(-1);
    check("a message started as Help24 Security is sent from security@ and filed under Security",
      started.from === "Help24 Security <security@help24.co.ke>" && startedConv.label === "security", `${started.from} / ${startedConv.label}`);

    // dataprotection@ is its own inbox too: never in the support view or the Security view, answered as Help24 Data Protection.
    const dp = fake.support.inbound({ from: DAVE, name: "Dave Kamau", to: "dataprotection@help24.co.ke", subject: "Please delete my data", text: "I would like my account data deleted." });
    await goto(`${APP}/dashboard/inbox`);
    await waitFor(`!!document.querySelector('[data-testid="inbox-status-filters"]') && !!document.querySelector('[data-testid="dataprotection-open"]')`, "inbox with data protection count", 15000);
    check("dataprotection@ mail stays out of the support view, which shows a Data protection count instead",
      !(await evaluate(bodyHas("Please delete my data"))) && (await evaluate(`document.querySelector('[data-testid="dataprotection-open"]').textContent === "1"`)));
    await goto(`${APP}/dashboard/inbox?label=security`);
    await waitFor(bodyHas("Odd reset email"), "security inbox again", 15000);
    check("dataprotection@ mail stays out of the Security view", !(await evaluate(bodyHas("Please delete my data"))));
    await goto(`${APP}/dashboard/inbox?label=dataprotection`);
    await waitFor(bodyHas("Please delete my data"), "data protection inbox", 15000);
    check("the Data protection view lists it on its own",
      !(await evaluate(bodyHas("About your verification"))) && !(await evaluate(bodyHas("Odd reset email"))));
    await goto(`${APP}/dashboard/inbox/${dp.id}`);
    await waitFor(`!!document.querySelector('[data-testid="composer"]') && ${bodyHas("from dataprotection@help24.co.ke, signed Help24 Data Protection")}`, "data protection thread", 15000);
    check("the conversation says it is in Data protection (dataprotection@)", await evaluate(bodyHas("Data protection (dataprotection@)")));
    await fill("#composer-text", "We have your request and will confirm once your data is deleted.");
    await clickText("Send reply");
    await waitFor(`${bodyHas("Waiting on member")} && ${bodyHas("Emailed")}`, "data protection reply sent", 15000);
    const dpOut = fake.support.mailOut.at(-1);
    check("a data protection reply is emailed from dataprotection@, signed Help24 Data Protection",
      dpOut.from === "Help24 Data Protection <dataprotection@help24.co.ke>" && dpOut.text.endsWith("Help24 Data Protection\nhelp24.co.ke"), dpOut.from);

    // Writing first from the Data protection view starts it as Help24 Data Protection.
    await goto(`${APP}/dashboard/inbox?label=dataprotection`);
    await waitFor(`!!document.querySelector('[data-testid="dataprotection-new"]')`, "data protection new link", 15000);
    await click('[data-testid="dataprotection-new"]');
    await waitFor(`!!document.querySelector('input[name="new-from"][value="dataprotection"]')?.checked && ${bodyHas("Sent from dataprotection@help24.co.ke, signed Help24 Data Protection")}`, "new message as data protection", 15000);
    check("New message from the Data protection view starts as Help24 Data Protection", true);
    await fill("#new-email", DAVE);
    await fill("#new-subject", "Your data request");
    await fill("#new-body", "Your account data has been deleted.");
    await clickText("Send");
    await waitFor(`location.pathname.startsWith("/dashboard/inbox/") && ${bodyHas("Your data request")} && ${bodyHas("Emailed")}`, "data protection conversation started", 15000);
    const dpStarted = fake.support.mailOut.at(-1);
    const dpStartedConv = fake.support.conversations.at(-1);
    check("a message started as Help24 Data Protection is sent from dataprotection@ and filed under Data protection",
      dpStarted.from === "Help24 Data Protection <dataprotection@help24.co.ke>" && dpStartedConv.label === "dataprotection", `${dpStarted.from} / ${dpStartedConv.label}`);

    // Message Help24: a member writes from the app; the answer goes back to the app, not by email.
    const app = fake.support.fromApp({
      email: DAVE, name: "Dave Kamau", text: "How do I change my phone number?",
      photos: [`${FAKE}/fake-doc/Screenshot`, `${FAKE}/fake-doc/Receipt`],
    });
    await goto(`${APP}/dashboard/inbox`);
    await waitFor(bodyHas("How do I change my phone number?"), "app message listed", 15000);
    check("a message from the app is in the Inbox, marked App",
      await evaluate(`[...document.querySelectorAll('[data-testid="inbox-list"] li')].some((r) => r.innerText.includes("How do I change my phone number?") && !!r.querySelector('[data-testid="row-app"]'))`));
    await goto(`${APP}/dashboard/inbox/${app.id}`);
    await waitFor(`!!document.querySelector('[data-testid="composer"]') && ${bodyHas("Sent to Dave Kamau in the Help24 app as Help24 Support, with a notification.")}`, "app thread", 15000);
    check("an app thread says where it came from and that answers go to the app, with no forged-sender warning",
      (await evaluate(`${bodyHas("Support, in the app")} && ${bodyHas("Written from the Help24 app")}`)) && !(await evaluate(bodyHas("Sender not verified"))));
    await waitFor(`[...document.querySelectorAll('[data-testid="message-photos"] img')].filter((i) => i.complete && i.naturalWidth > 0).length === 2`, "photos loaded", 15000);
    check("the member's photos show in the conversation as buttons, not links to another tab",
      (await evaluate(`[...document.querySelectorAll('[data-testid="message-photos"] button')].length === 2 && document.querySelectorAll('[data-testid="message-photos"] a').length === 0`))
        && !(await evaluate(bodyHas("in the copy sent to the team inbox"))));
    await shot("19-inbox-app-photos.png", true);
    await evaluate(`document.querySelector('[data-testid="message-photos"] button').click()`);
    await waitFor(`!!document.querySelector('[role="dialog"][aria-modal="true"] img')`, "photo viewer", 5000);
    check("a photo opens over the page, the address bar unchanged, and moves to the next",
      (await evaluate(`location.pathname.startsWith('/dashboard/inbox/') && ${bodyHas("1 of 2")}`)));
    await evaluate(`window.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight' }))`);
    await waitFor(bodyHas("2 of 2"), "next photo", 5000);
    await evaluate(`window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))`);
    await waitFor(`!document.querySelector('[role="dialog"][aria-modal="true"]')`, "photo viewer closed", 5000);
    const mailBefore = fake.support.mailOut.length;
    await fill("#composer-text", "Go to Profile, then Sign-in methods.");
    await clickText("Send reply");
    await waitFor(`${bodyHas("Delivered in the app")} && ${bodyHas("Waiting on member")}`, "app reply delivered", 15000);
    const pushed = fake.support.pushOut.at(-1);
    check("an answer to an app thread is delivered in the app with a notification, never emailed",
      fake.support.mailOut.length === mailBefore && pushed?.type === "support_reply" && pushed.body === "Go to Profile, then Sign-in methods.", JSON.stringify(pushed));
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("provider verifications");
  {
    const V = "/dashboard/trust-safety/verifications";
    const idCheck = fake.addVerification({ name: "Achieng Otieno", profession: "Nanny", kind: "id", document_type: "national_id", document_label: "National ID", files: ["Front", "Back", "Selfie holding the ID"], hoursAgo: 30 });
    const careCheck = fake.addVerification({ name: "Achieng Otieno", profession: "Nanny", kind: "care", document_type: "receipt", document_label: "eCitizen application receipt", files: ["Receipt"], hoursAgo: 29 });
    const tutor = fake.addVerification({ name: "Brian Mwangi", profession: "Tutor", kind: "id", document_type: "passport", document_label: "Passport", files: ["Photo page", "Selfie holding the passport"], hoursAgo: 1 });

    await goto(`${APP}${V}`);
    await waitFor(`${bodyHas("Achieng Otieno")} && ${bodyHas("Brian Mwangi")}`, "verification queue");
    check("the queue lists every waiting submission, and flags the ones past the 24-hour promise",
      await evaluate(`/waiting over 24 h/i.test(document.body.innerText) && document.body.innerText.split("Over 24 h").length - 1 === 2`));
    check("the queue is in the Trust & Safety tabs and the sidebar",
      await evaluate(`!!document.querySelector('a[href="${V}"][aria-current="page"]') || [...document.querySelectorAll('a[href="${V}"]')].length >= 2`));

    await goto(`${APP}${V}/${careCheck}`);
    await waitFor(bodyHas("eCitizen application receipt"), "care check page");
    check("a Care check cannot be approved before the ID it includes",
      await evaluate(`${bodyHas("Review this provider's ID first")} && [...document.querySelectorAll("button")].find(b => b.textContent.trim() === "Approve…").disabled`));
    check("the reviewer sees what is at stake: the provider's care listing and when it will be hidden",
      await evaluate(`${bodyHas("Evening babysitting in Nyali")} && ${bodyHas("Not yet verified")}`));

    await goto(`${APP}${V}/${idCheck}`);
    await waitFor(`${bodyHas("Selfie holding the ID")} && document.querySelectorAll("figure img").length === 3`, "id check page");
    check("each document is shown, named by what it is", await evaluate(`[...document.querySelectorAll("figcaption")].map(f => f.textContent).join("|") === "Front|Back|Selfie holding the ID"`));
    await shot("15-verification-detail.png", true);
    await clickText("Approve…");
    await waitFor(bodyHas("Confirm approval"), "approval confirmation");
    check("approving asks for one deliberate confirmation first", fake.verificationReviews.length === 0);
    await clickText("Confirm approval");
    await waitFor(`${bodyHas("Decisions are final")}`, "approved", 15000);
    check("the approval is recorded once, by this admin", fake.verificationReviews.length === 1 && fake.verificationReviews[0].decision === "approve" && fake.verificationReviews[0].admin_email === ALICE);

    await goto(`${APP}${V}/${tutor}`);
    await waitFor(bodyHas("Passport"), "tutor page");
    await clickText("Reject…");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "reject dialog");
    await clickText("The photo is blurred or too dark to read. Please retake it in good light.", '[role="dialog"] button');
    await clickText("Reject", '[role="dialog"] button');
    await waitFor(`${bodyHas("Reason sent: ")} && !document.querySelector('[role="dialog"]')`, "rejected", 15000);
    check("a rejection carries the reason the provider will read", fake.verificationStatus(tutor) === "rejected" && /blurred/.test(fake.verificationReviews.at(-1).reason ?? ""));

    await goto(`${APP}${V}`);
    check("decided submissions leave the waiting list",
      await waitFor(`${bodyHas("Achieng Otieno")} && !(${bodyHas("Brian Mwangi")})`, "queue after decisions", 15000).then(() => true, () => false));
    await sleep(800);
    await shot("14-verifications-queue.png", true);
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("provider card analytics");
  {
    await goto(`${APP}/dashboard/partners/cards`);
    await waitFor(`!!document.querySelector('[data-testid="provider-card-stats"]') && ${bodyHas("Achieng Otieno")}`, "card stats");
    const text = await evaluate(`document.querySelector('[data-testid="provider-card-stats"]').innerText`);
    check("the card page answers 'is it being shared?': opens, channel, providers, taps into the app",
      /14/.test(text) && text.includes("9 from the QR code · 5 from a link") && /PROVIDERS WHOSE CARD WAS OPENED\s*2/i.test(text) && text.includes("Android 12"), text.slice(0, 200));
    check("it is a tab of Partners, next to Agents", await evaluate(`[...document.querySelectorAll('a[href="/dashboard/partners/cards"]')].length >= 2`));
    await sleep(500);
    await shot("16-provider-cards.png", true);
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("partner portal");
  {
    const PARTNER = `http://127.0.0.1:${APP_PORT}`;
    const AGENT_EMAIL = "wanjiru.agent@help24.test", AGENT_PW = "Partner-pass-31";
    const onAdmin = await fetch(`${APP}/partners`, { redirect: "manual" });
    check("the partner portal does not exist on the admin host", onAdmin.status === 404, String(onAdmin.status));
    const signedOut = await fetch(`${PARTNER}/`, { redirect: "manual" });
    check("partner host, signed out: sent to the partner sign-in",
      signedOut.status === 307 && (signedOut.headers.get("location") ?? "").endsWith("/login"), signedOut.headers.get("location"));
    const adminOnPartner = await fetch(`${PARTNER}/dashboard/overview`, { redirect: "manual" });
    check("admin pages are not reachable from the partner host", adminOnPartner.status === 307 && (adminOnPartner.headers.get("location") ?? "").endsWith("/login"));

    await goto(`${APP}/dashboard/partners`);
    await waitFor(`!!document.querySelector('[data-testid="admin-partners"]')`, "admin partners");
    await clickText("Add agent");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "add agent dialog");
    await fill('[role="dialog"] input', "Wanjiru Agent");
    await fill('[role="dialog"] input[type="email"]', AGENT_EMAIL);
    await clickText("Add agent", '[role="dialog"] button');
    await waitFor(`!!document.querySelector('[data-testid="invite-link"]')`, "invite link", 15000);
    const inviteUrl = await evaluate(`document.querySelector('[data-testid="invite-link"] .font-mono').textContent`);
    const agent = fake.partnerAgentByEmail(AGENT_EMAIL);
    check("adding an agent gives a code and a one-time invitation on the partner host",
      !!agent && /^H24-[A-HJ-NP-Z2-9]{4}$/.test(agent.code) && inviteUrl.startsWith(`${PARTNER}/accept?token=`), inviteUrl.slice(0, 40));
    check("the invitation token is not what the database keeps", !fake.log.some((l) => l.body.includes(inviteUrl.split("token=")[1])));
    fake.creditToAgent(agent.id, DAVE, { active_days: 2 });
    fake.creditToAgent(agent.id, CAROL, { active_days: 1, method: "qr" });
    await clickText("Done", '[role="dialog"] button');
    await waitFor(`location.pathname.startsWith('/dashboard/partners/') && ${bodyHas("Members credited to Wanjiru Agent")}`, "agent page");
    check("admins see the agent's members whole, linked to each member page",
      await evaluate(`${bodyHas("dave Kamau")} && ${bodyHas("0712 345 678")} && !!document.querySelector('a[href^="/dashboard/users/"]')`));
    await shot("12-admin-partner.png", true);
    check("and can see exactly what the agent sees, without signing in as them",
      await evaluate(`${bodyHas("What Wanjiru Agent sees in the partner portal")}`));

    await goto(inviteUrl);
    await waitFor(bodyHas("Welcome, Wanjiru"), "invitation page");
    await fill('input[name="password"]', AGENT_PW);
    await fill('input[name="confirm"]', AGENT_PW);
    await clickText("Create my partner account");
    await waitFor(`location.origin === ${JSON.stringify(PARTNER)} && location.pathname === "/" && !!document.querySelector('[data-testid="partner-code"]')`, "partner overview", 20000);
    check("accepting the invitation signs the agent in to their own overview",
      (await evaluate(`document.querySelector('[data-testid="partner-code"]').textContent`)) === agent.code);
    // Each tile as label|value|hint, read paragraph by paragraph.
    const tiles = await evaluate(`[...document.querySelectorAll('.card')].map(c => [...c.querySelectorAll('p')].map(x => x.textContent.trim()).join('|')).join(' || ')`);
    check("overview: 2 credited, 1 qualified, 1 in progress",
      /Members credited\|2\|/.test(tiles) && /Qualified\|1\|/.test(tiles) && /In progress\|1\|/.test(tiles), tiles.slice(0, 240));
    check("the admin session on the admin host is untouched", !!(await pg.cookie(APP, "h24_admin_token")));

    await goto(`${PARTNER}/members`);
    await waitFor(`!!document.querySelector('[data-testid="partner-members"]')`, "partner members");
    const list = await evaluate(`document.querySelector('[data-testid="partner-members"]').innerText`);
    await shot("13-partner-members.png", true);
    check("members: first names and the last 3 digits only",
      list.includes("dave") && list.includes("•••• ••• 678") && !list.includes("Kamau") && !list.includes("0712 345 678"), list.slice(0, 160));
    check("members: progress toward qualifying is spelled out",
      list.includes("Qualified") && list.includes("In progress") && /Needs 1 more day/.test(list));
    check("no member's email anywhere on the partner page",
      !(await evaluate(`document.documentElement.outerHTML.includes(${JSON.stringify(DAVE)}) || document.documentElement.outerHTML.includes(${JSON.stringify(CAROL)})`)));
    await goto(`${PARTNER}/dashboard/overview`);
    check("a signed-in partner still cannot reach admin pages",
      await waitFor(`${bodyHas("404")} || ${bodyHas("could not be found")} || ${bodyHas("This page doesn't exist")}`, "404", 15000).then(() => true, () => false));

    await goto(`${PARTNER}/`);
    await waitFor(`!!document.querySelector('[data-testid="partner-code"]') && ${bodyHas("Members credited")}`, "overview again");
    await sleep(800);
    await shot("11-partner-overview.png", true);
    await clickText("Sign out");
    await waitFor(`location.pathname === "/login"`, "partner signed out");
    await fill('input[name="email"]', ALICE);
    await fill('input[name="password"]', ALICE_PW4);
    await clickText("Sign in");
    await waitFor(bodyHas("isn't a Help24 partner account"), "admin refused on partner host", 15000);
    check("an admin login is refused by the partner portal", true);

    // Forgot password on the partner host: the same answer for every address,
    // and an email only for an active agent with a login.
    const PARTNER_PW2 = "Partner-reset-2026x";
    const askReset = async (email) => {
      await goto(`${PARTNER}/login?reset=1`);
      await waitFor(bodyHas("Send reset link"), "partner reset mode");
      await fill("#partner-reset-email", email);
      await clickText("Send reset link");
      return waitFor(bodyHas(`sent a reset link to ${email}`), "partner reset answered", 15000).then(() => true, () => false);
    };
    const outboxBefore = fake.outbox.length;
    const sameForOthers = (await askReset(CAROL)) && (await askReset("nobody@help24.test"));
    await sleep(1500);
    check("partner Forgot password: a member's login and an unknown address get the same answer, and no email", sameForOthers && fake.outbox.length === outboxBefore);
    const agentAnswered = await askReset(AGENT_EMAIL);
    for (let i = 0; i < 40 && fake.outbox.length === outboxBefore; i++) await sleep(100);
    const pmail = fake.lastEmailTo(AGENT_EMAIL);
    check("partner Forgot password: the agent is emailed a link back to the partner host",
      agentAnswered && !!pmail && pmail.link.startsWith(`${PARTNER}/auth/callback#pkce_`), pmail?.link.replace(/#.*/, "#…"));
    check("the reset email speaks to any Help24 account, not to admins",
      !!pmail && pmail.subject === "Reset your Help24 password" && !/admin (account|security|password)/i.test(pmail.html));
    await goto(pmail.link);
    await waitFor(`location.origin === ${JSON.stringify(PARTNER)} && ${bodyHas("Set a new password")}`, "partner reset form", 20000);
    await fill('input[name="new-password"]', PARTNER_PW2);
    await fill('input[name="confirm-password"]', PARTNER_PW2);
    await click("form button[type=submit]");
    const partnerHome = await waitFor(`location.origin === ${JSON.stringify(PARTNER)} && !!document.querySelector('[data-testid="partner-code"]')`, "partner overview after reset", 20000).then(() => true, () => false);
    check("the link sets a new password on the partner host and lands on the agent's overview", partnerHome && fake.password(AGENT_EMAIL) === PARTNER_PW2);
    await clickText("Sign out");
    await waitFor(`location.pathname === "/login"`, "partner signed out after reset");

    await goto(`${APP}/dashboard/partners/${agent.id}`);
    await clickText("Pause agent");
    await waitFor(`!!document.querySelector('[role="dialog"] textarea')`, "pause dialog");
    await fill('[role="dialog"] textarea', "Testing the pause");
    await clickText("Confirm", '[role="dialog"] button');
    await waitFor(bodyHas("Paused"), "paused", 15000);
    check("pausing is recorded with who and why",
      fake.partnerEvents.some((e) => e.agent_id === agent.id && e.action === "suspended" && e.reason === "Testing the pause" && e.admin_email === ALICE));
    await goto(`${PARTNER}/login`);
    await fill('input[name="email"]', AGENT_EMAIL);
    await fill('input[name="password"]', PARTNER_PW2);
    await clickText("Sign in");
    await waitFor(bodyHas("partner account is paused"), "paused agent refused", 15000);
    check("a paused agent can no longer sign in", true);
    await goto(`${APP}/dashboard/partners`);
    await waitFor(`!!document.querySelector('[data-testid="admin-partners"]')`, "admin partners after pause");
    check("a paused agent leaves the Agents list and its count, and waits under a closed Paused agents line",
      await evaluate(`!(document.querySelector('[data-testid="agents-list"]')?.innerText ?? "").includes("Wanjiru Agent")
        && !!document.querySelector('[data-testid="paused-agents"]:not([open])')
        && document.querySelector('[data-testid="paused-agents"]').textContent.includes("Wanjiru Agent")
        && document.querySelector('[data-testid="admin-partners"] p').textContent.startsWith("0 agents")`));
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("live operations board");
  {
    await goto(`${APP}/dashboard/operations/live`);
    await waitFor(`!!document.querySelector('[data-testid="live-board"]')`, "live board");
    check("live board: the four headline figures and the panels render",
      await evaluate(`["In the app now", "Jobs in progress", "Held in escrow", "Paying out", "Requests waiting for anyone", "Happening now", "Sharing live location"].every(t => document.body.innerText.includes(t))`));
    check("live board: an empty minute reads as empty, not as a failed read",
      await evaluate(`${bodyHas("Nobody has the app open at the moment.")} && !(${bodyHas("Could not be read just now")})`));
    check("live board: says how fresh it is", await evaluate(bodyHas("refreshes every 30s")));
    await goto(`${APP}/dashboard/operations/controls`);
    await waitFor(`!!document.querySelector('[data-testid="versions-in-use"]')`, "versions in use");
    check("App controls shows the versions in use beside the gates", true);
  }

  /* ════════════════════════════════════════════════════════════════════ */
  section("member page");
  {
    const daveId = fake.idOf(DAVE);
    await goto(`${APP}/dashboard/users/${daveId}`);
    await waitFor(`${bodyHas("Trust & Safety record")} && ${bodyHas("Money for their work")}`, "member page");
    await shot("10-member.png", true);
    check("member page: activity, standing and push reach in the header",
      await evaluate(`${bodyHas("Active today")} && ${bodyHas("Good standing")} && ${bodyHas("Reach 1 phone")}`));
    check("member page: call and WhatsApp go to this member; Email opens the Inbox, sent as Help24 Support",
      await evaluate(`!!document.querySelector('a[href="tel:+254712345678"]') && !!document.querySelector('a[href="https://wa.me/254712345678"]') && !!document.querySelector('a[href^="/dashboard/inbox/new?email="]') && !document.querySelector('a[href^="mailto:"]')`));
    check("member page: Trust & Safety record links to the same member",
      await evaluate(`!!document.querySelector('a[href="/dashboard/trust-safety/users/${daveId}"]')`));
    check("member page: empty history reads as none, not as a failed read",
      await evaluate(`${bodyHas("Has not posted anything.")} && !(${bodyHas("Could not be read just now")})`));
    check("member page: the push token never reaches the page", !(await evaluate(`document.documentElement.outerHTML.includes("fcm-secret-token-e2e")`)));
    await goto(`${APP}/dashboard/users/not a valid id`);
    check("member page: a malformed id is a 404, not a query",
      await waitFor(`${bodyHas("404")} || ${bodyHas("could not be found")} || ${bodyHas("This page doesn't exist")} || ${bodyHas("not found")}`, "404", 15000).then(() => true, () => false),
      await evaluate("document.body.innerText.slice(0, 160)"));
  }

  /* ════════════════════════════════════════════════════════════════════ */
  // A listing posted as the wrong kind (migration 145): the provider who wrote
  // "Edger here anyone in need of plumber" posted it as a Request.
  section("listing type");
  {
    const listing = (id, over = {}) => ({
      id, title: "Edger here anyone in need of plumber", description: "Call me for any plumbing work",
      category: "Plumbing", location: "Muhoroni", latitude: null, longitude: null, urgency: "flexible", is_urgent: false,
      price: 0, type: "request", status: "open", archived_at: null, archived_by: null, author_user_id: fake.idOf(DAVE),
      author_name: null, selected_provider_id: null, created_at: new Date(Date.now() - 3 * 3600e3).toISOString(), attributes: {},
      ...over,
    });
    const OPEN = "5f0c2a8e-1b7d-4c3a-9e21-0d6f4b8a7c11";
    const TAKEN = "6a1d3b9f-2c8e-4d4b-8f32-1e7a5c9b8d22";
    fake.setTable("posts", [listing(OPEN), listing(TAKEN, { title: "Fix my gate", status: "assigned", selected_provider_id: fake.idOf(CAROL) })]);
    const saveButton = (label) => `[...document.querySelectorAll('[role="dialog"] button')].find((b) => b.textContent.trim() === ${JSON.stringify(label)})`;

    await goto(`${APP}/dashboard/marketplace/requests/${OPEN}`);
    await waitFor(`${bodyHas("Listing type")} && ${bodyHas("Edger here anyone in need of plumber")}`, "listing page", 30000);
    await waitFor(`!document.body.innerText.includes('Opening the console')`, "console ready", 30000).catch(() => {});
    check("listing page: says the kind in the app's words, and offers to change it",
      await evaluate(`${bodyHas("Request, shown in the app as Needs help.")} && !![...document.querySelectorAll("button")].find((b) => b.textContent.trim() === "Change type" && !b.disabled)`));

    await clickText("Change type");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "reclassify dialog");
    check("the dialog offers only the other kinds", await evaluate(
      `JSON.stringify([...document.querySelectorAll('[role="dialog"] input[name="listing-type"]')].map((i) => i.value)) === '["offer","job"]'`));
    check("reclassifying is refused without a reason", await evaluate(`${saveButton("Change to offer")}.disabled`));
    // Typed one letter at a time, as a person does: each letter re-renders the
    // dialog, and the dialog once re-focused its first field (a radio here) on
    // every render, closing a phone's keyboard after one letter.
    await click('[role="dialog"] textarea');
    await evaluate(`(() => { document.querySelector('[role="dialog"] textarea').focus(); return true; })()`);
    for (const ch of "The title says they offer plumbing") {
      await send("Input.insertText", { text: ch });
      await evaluate("new Promise(r => requestAnimationFrame(() => r(true)))");
    }
    check("the reason box keeps focus while typing letter by letter, and holds every letter", await evaluate(
      `document.activeElement === document.querySelector('[role="dialog"] textarea') && document.activeElement.value === "The title says they offer plumbing"`),
      await evaluate(`JSON.stringify({ focus: document.activeElement?.tagName + ":" + (document.activeElement?.name ?? ""), value: document.querySelector('[role="dialog"] textarea').value })`));
    await waitFor(`!${saveButton("Change to offer")}.disabled`, "save enabled");
    await clickText("Change to offer");
    await waitFor(`!document.querySelector('[role="dialog"]') && ${bodyHas("Changed: Request to Offer")}`, "reclassified", 15000);
    const first = fake.reclassifications.at(-1);
    check("one reclassify call: this listing, offer, the reason, as the signed-in admin",
      fake.reclassifications.length === 1 && first?.body.p_post_id === OPEN && first.body.p_type === "offer" &&
        first.body.p_employment_type === null && first.body.p_reason === "The title says they offer plumbing" && first.admin === ALICE,
      JSON.stringify(first));
    await waitFor(`${bodyHas("Offer, shown in the app as Offering.")} && !!document.querySelector('[data-testid="type-changes"]')`, "page refreshed", 15000);
    check("the page reads it back: the new kind, and the change with who and why",
      await evaluate(`(() => { const t = document.querySelector('[data-testid="type-changes"]').innerText; return t.includes("Request to Offer") && t.includes(${JSON.stringify(ALICE)}) && t.includes("The title says they offer plumbing"); })()`));
    await shot("25-listing-reclassified.png", true);

    await clickText("Change type");
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "reclassify dialog, again");
    await click('[role="dialog"] input[name="listing-type"][value="job"]');
    await fill('[role="dialog"] textarea', "They are hiring a full-time plumber");
    await waitFor(`!!document.querySelector('[role="dialog"] select[name="employment-type"]')`, "employment type field");
    check("a job is refused until it has an employment type", await evaluate(`${saveButton("Change to job")}.disabled`));
    await evaluate(`(() => {
      const s = document.querySelector('[role="dialog"] select[name="employment-type"]');
      Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "value").set.call(s, "full_time");
      s.dispatchEvent(new Event("change", { bubbles: true }));
    })()`);
    await waitFor(`!${saveButton("Change to job")}.disabled`, "job save enabled");
    await clickText("Change to job");
    await waitFor(`${bodyHas("Job, shown in the app as Hiring.")}`, "now a job", 15000);
    const second = fake.reclassifications.at(-1);
    check("to a job: the employment type goes with it, and the history lists both changes",
      fake.reclassifications.length === 2 && second?.body.p_type === "job" && second.body.p_employment_type === "full_time" &&
        (await evaluate(`document.querySelectorAll('[data-testid="type-changes"] li').length === 2`)),
      JSON.stringify(second));

    await goto(`${APP}/dashboard/marketplace/requests/${TAKEN}`);
    await waitFor(`${bodyHas("Listing type")} && ${bodyHas("Fix my gate")}`, "assigned listing", 30000);
    check("a listing with a provider keeps its type: the control is off and says why",
      await evaluate(`${bodyHas("It already has a provider, so its type stays.")} && [...document.querySelectorAll("button")].find((b) => b.textContent.trim() === "Change type").disabled`));
    check("nothing was sent for it", fake.reclassifications.every((r) => r.body.p_post_id !== TAKEN));

    // Marketplace > Wrong type: the live listings whose own words say the other
    // kind, by the app's own phrase check, each with Change type to hand.
    const MISLABELLED = "7b2e4c0a-3d9f-4e5c-9a43-2f8b6d0c9e33";
    const FINE = "8c3f5d1b-4e0a-4f6d-8b54-3a9c7e1d0f44";
    const ASKS = "9d4a6e2c-5f1b-4a7e-9c65-4b0d8f2e1a55";
    const GONE = "ae5b7f3d-6a2c-4b8f-8d76-5c1e9a3f2b66";
    const HIRED = "bf6c8a4e-7b3d-4c9a-9e87-6d2f0b4a3c77";
    const HINT = "c07d9b5f-8c4e-4dab-8f98-7e3a1c5b4d88";
    const ONE_HINT = "d18eac60-9d5f-4ebc-9fa9-8f4b2d6c5e99";
    fake.setTable("posts", [
      // Two hints ("fundi wa", "niko na"), listed first so the sort has to move it.
      listing(HINT, { title: "Fundi wa stima, niko na experience", description: "" }),
      // One hint alone says nothing, here or in the app.
      listing(ONE_HINT, { title: "Fundi wa fridge", description: "" }),
      listing(MISLABELLED),
      listing(FINE, { title: "Kitchen sink leaking, need someone today", description: "" }),
      listing(ASKS, { title: "Looking for a plumber in Westlands", description: "", type: "offer" }),
      listing(GONE, { title: "I am a fundi, call me", archived_at: new Date().toISOString(), archived_by: "author" }),
      listing(HIRED, { title: "We offer painting", status: "assigned", selected_provider_id: fake.idOf(CAROL) }),
    ]);
    const enabledChange = `[...document.querySelectorAll('[data-testid="type-check-list"] button')].filter((b) => b.textContent.trim() === "Change type" && !b.disabled)`;
    await goto(`${APP}/dashboard/marketplace/type-check`);
    await waitFor(`${bodyHas("Edger here anyone in need of plumber")} && !!document.querySelector('[data-testid="type-check-list"]')`, "wrong type list", 30000);
    await waitFor(`!document.body.innerText.includes('Opening the console')`, "console ready", 30000).catch(() => {});
    check("wrong type: in the marketplace tabs", await evaluate(`[...document.querySelectorAll("a")].some((a) => a.textContent.trim() === "Wrong type" && a.getAttribute("href") === "/dashboard/marketplace/type-check")`));
    check("wrong type: lists the live listings whose words say the other kind, and only those", await evaluate(`(() => {
      const t = document.querySelector('[data-testid="type-check-list"]').innerText;
      return t.includes("Edger here anyone in need of plumber") && t.includes("Looking for a plumber in Westlands") && t.includes("We offer painting")
        && !t.includes("Kitchen sink leaking") && !t.includes("I am a fundi, call me") && !t.includes("Fundi wa fridge");
    })()`), await evaluate(`document.querySelector('[data-testid="type-check-list"]').innerText.slice(0, 600)`));
    check("wrong type: says what each reads as, and the words that say so", await evaluate(`(() => {
      const cells = [...document.querySelectorAll('[data-testid="type-check-list-rows"] > li')].map((c) => c.innerText);
      return cells.some((c) => c.includes("Reads as offer") && c.includes("“anyone in need of”")) && cells.some((c) => c.includes("Reads as request") && c.includes("“looking for”"));
    })()`));
    check("wrong type: a listing with a provider is shown, but its type stays",
      await evaluate(`${bodyHas("It already has a provider, so its type stays.")} && ${enabledChange}.length === 3`));
    check("wrong type: hints only are marked weak and come after the clear ones", await evaluate(`(() => {
      const rows = [...document.querySelectorAll('[data-testid="type-check-list-rows"] > li')].map((r) => r.innerText);
      const hint = rows.findIndex((t) => t.includes("Fundi wa stima, niko na experience"));
      const clear = rows.findIndex((t) => t.includes("Looking for a plumber in Westlands"));
      return hint > clear && clear >= 0 && rows[hint].includes("Weak: words both kinds use") && !rows[clear].includes("Weak");
    })()`), await evaluate(`[...document.querySelectorAll('[data-testid="type-check-list-rows"] > li')].map((r) => r.innerText.split("\\n")[0]).join(" | ")`));

    await evaluate(`[...document.querySelectorAll('[data-testid="type-check-list-rows"] > li')].find((r) => r.innerText.includes("Edger here anyone in need of plumber")).querySelector("button").click()`);
    await waitFor(`!!document.querySelector('[role="dialog"]')`, "reclassify dialog from the list");
    check("wrong type: the dialog starts on the kind the words say",
      await evaluate(`document.querySelector('[role="dialog"] input[name="listing-type"]:checked')?.value === "offer"`));
    await fill('[role="dialog"] textarea', "Says anyone in need of plumber: an offer");
    await waitFor(`!${saveButton("Change to offer")}.disabled`, "save enabled from the list");
    await clickText("Change to offer");
    await waitFor(`!document.querySelector('[role="dialog"]') && !document.querySelector('[data-testid="type-check-list"]').innerText.includes("Edger here anyone in need of plumber")`, "left the list", 15000);
    const fromList = fake.reclassifications.at(-1);
    check("wrong type: reclassified from the list, and it leaves the list",
      fromList?.body.p_post_id === MISLABELLED && fromList.body.p_type === "offer" &&
        (await evaluate(`document.querySelector('[data-testid="type-check-list"]').innerText.includes("Looking for a plumber in Westlands")`)),
      JSON.stringify(fromList));
    check("wrong type: its note leaves with it, not onto the row below",
      await evaluate(`!document.querySelector('[data-testid="type-check-list"]').innerText.includes("Changed:")`));
    await shot("26-wrong-type-list.png", true);
  }

  // Desktop: the shell is one screen tall and only <main> scrolls, so the rail
  // stays put. If anything on the page escapes that box the DOCUMENT scrolls
  // and carries the rail up with it.
  await send("Emulation.setDeviceMetricsOverride", { width: 1366, height: 768, deviceScaleFactor: 1, mobile: false });
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${bodyHas("Change password")} && !document.body.innerText.includes('Opening the console')`, "settings desktop");
  await sleep(400);
  const desk = await evaluate(`(() => {
    const doc = document.scrollingElement;
    const main = document.querySelector("main");
    main.scrollTop = main.scrollHeight;
    window.scrollTo(0, 99999);
    const escaping = [...document.body.querySelectorAll("*")]
      .filter((el) => !main.contains(el) && el.getBoundingClientRect().bottom > innerHeight + 1 && getComputedStyle(el).position !== "fixed")
      .slice(0, 6)
      .map((el) => el.tagName.toLowerCase() + "." + String(el.className).split(" ").slice(0, 4).join(".") + " bottom=" + Math.round(el.getBoundingClientRect().bottom));
    return JSON.stringify({ docOverflow: doc.scrollHeight - doc.clientHeight, windowScrollY: window.scrollY, escaping });
  })()`);
  const deskState = JSON.parse(desk);
  check("desktop Settings: only <main> scrolls — the document never moves the rail",
    deskState.docOverflow <= 0 && deskState.windowScrollY === 0, desk);

  // The rail opens while the pointer is on it and folds when it leaves, over
  // the page (the content never moves). "Keep open" pins it.
  const rail = () => evaluate(`(() => { const n = document.querySelector('nav[aria-label="Console"]'); const m = document.querySelector("main");
    return JSON.stringify({ w: Math.round(n.getBoundingClientRect().width), mainLeft: Math.round(m.getBoundingClientRect().left), label: !!n.querySelector('a[href="/dashboard/inbox"]')?.innerText.trim() }); })()`).then(JSON.parse);
  const mouse = (x, y) => send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  await evaluate(`localStorage.removeItem("help24-admin-rail"), true`);
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${bodyHas("Change password")}`, "settings desktop, hover rail");
  await mouse(900, 400);
  await sleep(500);
  const railRest = await rail();
  check("rail: by default it rests as icons", railRest.w === 68 && !railRest.label, JSON.stringify(railRest));
  await mouse(30, 300);
  await sleep(600);
  const railOpen = await rail();
  check("rail: hovering opens it, with labels, over the page (content does not move)",
    railOpen.w === 244 && railOpen.label && railOpen.mainLeft === railRest.mainLeft, JSON.stringify(railOpen));
  await mouse(900, 400);
  await sleep(900);
  const railGone = await rail();
  check("rail: moving away folds it again by itself", railGone.w === 68, JSON.stringify(railGone));
  await mouse(30, 700);
  await sleep(600);
  await click('nav[aria-label="Console"] button[aria-label="Keep sidebar open"]');
  await mouse(900, 400);
  await sleep(900);
  const railPinned = await rail();
  check("rail: Keep open pins it beside the content, and it stays when the pointer leaves",
    railPinned.w === 244 && railPinned.mainLeft > railRest.mainLeft && (await evaluate(`localStorage.getItem("help24-admin-rail") === "pinned"`)), JSON.stringify(railPinned));
  await shot("rail-pinned.png");
  await click('nav[aria-label="Console"] button[aria-label="Collapse sidebar"]');
  await mouse(900, 400);
  await sleep(900);
  check("rail: Collapse returns it to opening on hover", (await rail()).w === 68);
  await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
  await goto(`${APP}/dashboard/settings`);
  await waitFor(`${bodyHas("Change password")} && !document.body.innerText.includes('Opening the console')`, "settings mobile");
  check("no horizontal scroll at 390px", await evaluate("document.documentElement.scrollWidth <= document.documentElement.clientWidth"));
  await shot("2-settings-mobile.png", true);
  await click('button[aria-label="Open navigation"]');
  await sleep(500);
  check("the mobile drawer carries the Settings entry", await evaluate(`[...document.querySelectorAll('nav[aria-label="Mobile navigation"] a')].some(a => a.getAttribute('href') === '/dashboard/settings')`));
  await shot("3-drawer-mobile.png");
  // The device is in dark mode and nobody picked a theme: the console follows it.
  await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "dark" }] });
  await goto(`${APP}/dashboard/operations/live`);
  await waitFor(`!!document.querySelector('[data-testid="live-board"]')`, "live board in dark");
  const darkBg = await evaluate(`getComputedStyle(document.querySelector("main")).backgroundColor + " | " + getComputedStyle(document.querySelector(".card")).backgroundColor`);
  check("dark device, no saved theme: the dashboard renders dark", !/rgb(2[45]d, 2[45]d, 2[45]d)/.test(darkBg), darkBg);
  await shot("14-dashboard-dark-phone.png");
  await send("Emulation.setEmulatedMedia", { features: [] });
  await send("Emulation.setDeviceMetricsOverride", { width: 640, height: 1100, deviceScaleFactor: 1, mobile: false });
  await goto(pathToFileURL(join(ARTIFACTS, "reset-email.html")).href);
  await shot("7-reset-email.png", true);
  await send("Emulation.clearDeviceMetricsOverride");

  /* ════════════════════════════════════════════════════════════════════ */
  section("nothing secret where it does not belong");
  const tokens = fake.outbox.map((m) => m.token);
  const appRequests = pg.requests.filter((r) => r.url.startsWith(APP));
  const misplaced = pg.requests.filter((r) => SECRETS.some((s) => r.postData.includes(s)) && !r.url.startsWith(`${FAKE}/auth/v1/`) && !r.url.startsWith(`${APP}/accept-invite`)
    // The partner portal's own sign-in and invitation forms (server actions).
    && !r.url.startsWith(`http://127.0.0.1:${APP_PORT}/accept`) && !r.url.startsWith(`http://127.0.0.1:${APP_PORT}/login`));
  check("passwords went only to the auth provider — or to the invite form's own server action", misplaced.length === 0, misplaced.map((r) => r.url).join(", "));
  check("no recovery token ever reached a Help24 URL or request body", !appRequests.some((r) => tokens.some((t) => r.url.includes(t) || r.postData.includes(t))));
  const logText = serverOutput.join("");
  check("server logs: no password, no recovery token", !SECRETS.some((s) => logText.includes(s)) && !tokens.some((t) => logText.includes(t)));
  check("browser console: no password, no recovery token", !pg.consoleLines.some((l) => SECRETS.some((s) => l.includes(s)) || tokens.some((t) => l.includes(t))));
  if (/GET \/auth\/callback\?code=/.test(logText)) note("the dev server's request log prints /auth/callback?code=… — Supabase's one-time PKCE code, useless without this browser's verifier");
  /* ════════════════════════════════════════════════════════════════════ */
  section("session limits");
  // 12 hours after signing in, the console asks for a fresh sign-in.
  await pg.clearCookies();
  fake.ageNextSession(13 * 3600);
  await signIn(ZURI, ZURI_PW);
  const limited = await waitFor(`location.search.includes("error=session-limit") && ${bodyHas("sign in again every 12 hours")}`, "12-hour limit", 30000).then(() => true, () => false);
  check("session limits: a sign-in older than 12 hours is sent back to sign in, and told why", limited);
  check("session limits: …with the Supabase session and the admin cookie both gone",
    !(await pg.cookie(APP, "h24_admin_token")) && (await sessionCookies()).length === 0);
  await goto(`${APP}/dashboard/overview`);
  check("session limits: …and it cannot simply come back", await waitFor(pathIs("/login"), "still signed out").then(() => true, () => false));
  // A fresh sign-in, even with a stale idle mark from earlier in this browser, works.
  await evaluate(`localStorage.setItem("h24_admin_active_at", String(Date.now() - 5 * 3600e3)), true`);
  await signIn(ZURI, ZURI_PW);
  await waitFor(`location.pathname.startsWith("/dashboard")`, "fresh sign-in lands", 30000);
  await sleep(1500);
  check("session limits: a fresh sign-in is never mistaken for yesterday's idle tab", await evaluate(`location.pathname.startsWith("/dashboard")`));
  // 30 minutes with no activity signs every console tab out.
  await openRail();
  await clickText("Sign out", "nav button");
  await waitFor(pathIs("/login"), "signed out");
  fake.ageNextSession(40 * 60);
  await signIn(ZURI, ZURI_PW);
  await waitFor(`location.pathname.startsWith("/dashboard")`, "40-minute-old sign-in lands", 30000);
  await evaluate(`localStorage.setItem("h24_admin_active_at", String(Date.now() - 35 * 60e3)), true`);
  await goto(`${APP}/dashboard/overview`);
  const idled = await waitFor(`location.search.includes("error=signed-out-idle") && ${bodyHas("30 minutes without activity")}`, "idle sign-out", 30000).then(() => true, () => false);
  check("session limits: 30 minutes without activity signs the console out, and says why", idled);
  check("session limits: …ending the Supabase session too", (await sessionCookies()).length === 0);
  /* ════════════════════════════════════════════════════════════════════ */
  section("installed on a phone");
  const fireInstall = `(() => { const e = new Event("beforeinstallprompt", { cancelable: true }); e.prompt = () => { window.__installPrompted = true; return Promise.resolve(); }; e.userChoice = Promise.resolve({ outcome: "accepted" }); window.dispatchEvent(e); return true; })()`;
  const loginHydrated = `(() => { const el = document.querySelector("input[type=email]"); return !!el && Object.keys(el).some((k) => k.startsWith("__reactProps")); })()`;
  const appCookieHeader = async () => (await pg.cookies(APP)).map((c) => `${c.name}=${c.value}`).join("; ");
  const navigatedTo = (since, path) => pg.requests.slice(since).some((r) => r.method === "GET" && r.url.startsWith(`${APP}${path}`));
  const posted = (since, path) => pg.requests.slice(since).some((r) => r.method === "POST" && r.url === `${APP}${path}`);

  // The install offer: phones only. Chrome's own announcement is held back
  // here (this browser sends one whenever it likes), so each check decides
  // whether there is one: the synthetic event below.
  const { identifier: noRealPromptScript } = await send("Page.addScriptToEvaluateOnNewDocument", {
    source: `addEventListener("beforeinstallprompt", (e) => { if (e.isTrusted) { e.preventDefault(); e.stopImmediatePropagation(); } }, true);`,
  });
  await pg.clearCookies();
  await goto(`${APP}/login`);
  await evaluate(`localStorage.removeItem("h24_install_dismissed_at"), true`);
  await waitFor(loginHydrated, "login hydrated");
  await evaluate(fireInstall);
  await sleep(2200);
  check("install: never offered on a laptop or desktop", !(await evaluate(bodyHas("Install Help24 Admin"))));

  await send("Emulation.setUserAgentOverride", {
    userAgent: "Mozilla/5.0 (Linux; Android 14; SM-G986B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36",
    userAgentMetadata: { platform: "Android", platformVersion: "14", architecture: "", model: "SM-G986B", mobile: true, brands: [{ brand: "Chromium", version: "131" }] },
  });
  await send("Emulation.setDeviceMetricsOverride", { width: 412, height: 915, deviceScaleFactor: 2, mobile: true });
  await send("Emulation.setTouchEmulationEnabled", { enabled: true, maxTouchPoints: 5 });
  await goto(`${APP}/login`);
  await waitFor(loginHydrated, "login hydrated on a phone");
  // Chrome often withholds its install announcement (and other browsers never
  // send one): the banner then says where the browser keeps it.
  check("install: with no announcement from the browser, it says where the menu keeps it",
    await waitFor(bodyHas("From the browser menu, add it to your Home screen."), "manual install line", 10000).then(() => true, () => false));
  await goto(`${APP}/login`);
  await waitFor(loginHydrated, "login hydrated on a phone, again");
  await evaluate(fireInstall);
  const offered = await waitFor(bodyHas("Install Help24 Admin"), "install offer", 10000).then(() => true, () => false);
  check("install: offered on a phone, once the page has settled", offered);
  await sleep(400);
  await shot("15-install-offer-phone.png");
  await clickText("Install");
  check("install: one tap opens the phone's own install prompt", await waitFor("window.__installPrompted === true", "install prompt", 5000).then(() => true, () => false));
  check("install: …and the offer goes away", await waitFor(`!(${bodyHas("Install Help24 Admin")})`, "offer gone", 5000).then(() => true, () => false));
  await goto(`${APP}/login`);
  await waitFor(loginHydrated, "login hydrated again");
  await evaluate(fireInstall);
  await waitFor(bodyHas("Install Help24 Admin"), "install offer again", 10000);
  await clickText("Not now");
  await waitFor(`!(${bodyHas("Install Help24 Admin")})`, "offer dismissed", 5000);
  await goto(`${APP}/login`);
  await waitFor(loginHydrated, "login hydrated after Not now");
  await evaluate(fireInstall);
  await sleep(2200);
  check("install: \"Not now\" keeps it away", !(await evaluate(bodyHas("Install Help24 Admin"))));

  // Opened from the home screen, with a fingerprint the virtual authenticator supplies.
  const { identifier: standaloneScript } = await send("Page.addScriptToEvaluateOnNewDocument", {
    source: `(() => { const real = window.matchMedia.bind(window); window.matchMedia = (q) => /display-mode:\\s*standalone/.test(q) ? { matches: true, media: q, onchange: null, addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {}, dispatchEvent() { return false; } } : real(q); })();`,
  });
  await send("WebAuthn.enable", { enableUI: false });
  const { authenticatorId } = await send("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  });
  await pg.clearCookies();
  fake.ageNextSession(40 * 60);
  await goto(`${APP}/login`);
  await evaluate(`localStorage.setItem("h24_admin_active_at", String(Date.now())), localStorage.removeItem("h24_stay_signed_in_dismissed_at"), true`);
  await signIn(ZURI, ZURI_PW);
  await waitFor(`location.pathname.startsWith("/dashboard")`, "installed sign-in lands", 30000);
  const stayOffer = await waitFor(bodyHas("Stay signed in on this phone"), "stay-signed-in offer", 15000).then(() => true, () => false);
  check("installed: offers to stay signed in with the phone's fingerprint or face", stayOffer);
  check("installed: no install offer inside the installed app", !(await evaluate(bodyHas("Install Help24 Admin"))));
  await sleep(400);
  await shot("16-stay-signed-in-offer.png");
  await clickText("Turn on");
  check("installed: turning it on saves a passkey and says so", await waitFor(bodyHas("Done. This phone stays signed in."), "trusted", 15000).then(() => true, () => false));
  const deviceCookie = await pg.cookie(APP, "h24_device");
  const unlockCookie = await pg.cookie(APP, "h24_unlock");
  check("installed: the trust is httpOnly cookies the page itself cannot read",
    !!deviceCookie?.httpOnly && !!unlockCookie?.httpOnly && !(await evaluate(`document.cookie.includes("h24_")`)));

  // Hours away from the app: the console is locked, not signed out.
  await send("Network.deleteCookies", { name: "h24_unlock", url: APP });
  const locked = await fetch(`${APP}/dashboard/payments`, { redirect: "manual", headers: { cookie: await appCookieHeader() } });
  check("locked: hours later a console page answers with the lock screen, never the page",
    locked.status >= 300 && locked.status < 400 && (locked.headers.get("location") ?? "").includes("/unlock?next=%2Fdashboard%2Fpayments"), `${locked.status} ${locked.headers.get("location")}`);
  const forgedUnlock = await fetch(`${APP}/api/device/unlock`, { method: "POST", headers: { cookie: await appCookieHeader(), "content-type": "application/json" }, body: JSON.stringify({ id: "x", rawId: "x", type: "public-key", response: {} }) });
  check("locked: a made-up unlock is refused", forgedUnlock.status >= 400, String(forgedUnlock.status));
  const forgedDevice = deviceCookie.value.replace(/^[^.]+/, Buffer.from(JSON.stringify({ v: 1, s: "someone-else", c: "c", k: "k", t: 1 })).toString("base64url"));
  const forgedRes = await fetch(`${APP}/api/device/unlock-options`, { method: "POST", headers: { cookie: (await appCookieHeader()).replace(deviceCookie.value, forgedDevice) } });
  check("locked: a device cookie that was tampered with is not trusted", forgedRes.status === 403, String(forgedRes.status));

  let pmark = pg.requests.length;
  await goto(`${APP}/dashboard/payments`);
  const reopened = await waitFor(`location.pathname === "/dashboard/payments" && !location.search.includes("error")`, "unlocked back to payments", 30000).then(() => true, () => false);
  check("locked: opening the app shows the lock, the fingerprint opens it, and it lands where it was going",
    reopened && navigatedTo(pmark, "/unlock?next=") && posted(pmark, "/api/device/unlock"));
  check("locked: …without signing in again (the sign-in and the admin key are both there)",
    (await sessionCookies()).length > 0 && !!(await pg.cookie(APP, "h24_admin_token")) && !navigatedTo(pmark, "/login"));

  // 30 idle minutes in an open app lock it too.
  pmark = pg.requests.length;
  await evaluate(`localStorage.setItem("h24_admin_active_at", String(Date.now() - 35 * 60e3)), true`);
  await goto(`${APP}/dashboard/overview`);
  // The page opens, sees the stale activity time, locks, and is unlocked again.
  for (const t0 = Date.now(); !posted(pmark, "/api/device/unlock") && Date.now() - t0 < 30000; ) await sleep(150);
  const idleLocked = await waitFor(`location.pathname === "/dashboard/overview"`, "back after the idle lock", 30000).then(() => true, () => false);
  check("idle: 30 minutes without activity locks the installed app instead of signing out",
    idleLocked && posted(pmark, "/api/device/lock") && navigatedTo(pmark, "/unlock?next=") && !navigatedTo(pmark, "/login") && (await sessionCookies()).length > 0);

  // Signing out keeps the phone trusted; the next password sign-in goes straight in.
  await openRail();
  await clickText("Sign out", "nav button");
  await waitFor(pathIs("/login"), "signed out of the trusted phone");
  check("sign out: the unlock goes, the phone's passkey stays", !(await pg.cookie(APP, "h24_unlock")) && !!(await pg.cookie(APP, "h24_device")));
  pmark = pg.requests.length;
  await evaluate(`localStorage.setItem("h24_admin_active_at", String(Date.now())), true`);
  await signIn(ZURI, ZURI_PW);
  await waitFor(`location.pathname.startsWith("/dashboard")`, "trusted sign-in lands", 30000);
  await sleep(2500);
  check("sign in: no fingerprint asked straight after a password, and no second offer",
    !navigatedTo(pmark, "/unlock") && !(await evaluate(bodyHas("Stay signed in on this phone"))));

  // Once a month the phone asks for a full sign-in.
  await openRail();
  await clickText("Sign out", "nav button");
  await waitFor(pathIs("/login"), "signed out before the 30-day check");
  fake.ageNextSession(31 * 24 * 3600);
  await signIn(ZURI, ZURI_PW);
  check("30 days: a trusted phone asks for a full sign-in once a month, and says why",
    await waitFor(`location.search.includes("error=session-limit-trusted") && ${bodyHas("once a month")}`, "30-day limit", 30000).then(() => true, () => false));

  // "Sign in another way" forgets the phone, so a deleted passkey can never trap anyone.
  const { identifier: noPasskeyScript } = await send("Page.addScriptToEvaluateOnNewDocument", {
    source: `navigator.credentials.get = () => Promise.reject(new DOMException("closed", "NotAllowedError"));`,
  });
  // A sign-in 40 minutes old on a trusted phone is locked: the lock screen,
  // where this phone's passkey is (in this test) not available.
  fake.ageNextSession(40 * 60);
  await signIn(ZURI, ZURI_PW);
  await waitFor(`location.pathname === "/unlock" && ${bodyHas("Sign in another way")}`, "lock screen", 30000);
  await sleep(400);
  await shot("17-unlock-screen.png");
  await clickText("Sign in another way");
  await waitFor(pathIs("/login"), "signed in another way");
  check("lock screen: \"Sign in another way\" signs out and stops trusting the phone",
    !(await pg.cookie(APP, "h24_device")) && (await sessionCookies()).length === 0);

  await send("Page.removeScriptToEvaluateOnNewDocument", { identifier: noPasskeyScript });
  await send("Page.removeScriptToEvaluateOnNewDocument", { identifier: noRealPromptScript });
  await send("Page.removeScriptToEvaluateOnNewDocument", { identifier: standaloneScript });
  await send("WebAuthn.removeVirtualAuthenticator", { authenticatorId });
  await send("WebAuthn.disable");
  await send("Emulation.setTouchEmulationEnabled", { enabled: false });
  await send("Emulation.clearDeviceMetricsOverride");
  await send("Emulation.setUserAgentOverride", { userAgent: "" });


  const thrown = pg.exceptions.filter((e) => !/overview|recharts/i.test(e));
  check("no uncaught browser exceptions", thrown.length === 0, thrown.slice(0, 3).join(" || "));
} catch (err) {
  exitCode = 1;
  check("run aborted", false, err.stack ?? String(err));
  if (browser) {
    try { await browser.page.shot(join(SHOTS, "FAIL.png")); } catch {}
    writeFileSync(join(ARTIFACTS, "browser-console.log"), [
      ...browser.page.consoleLines, "--- exceptions ---", ...browser.page.exceptions,
      "--- last requests ---", ...browser.page.requests.slice(-30).map((r) => `${r.method} ${r.url}`),
    ].join("\n"));
  }
  writeFileSync(join(ARTIFACTS, "fake.log"), fake.log.slice(-60).map((l) => `${l.method} ${l.path}`).join("\n"));
} finally {
  writeFileSync(join(ARTIFACTS, "server.log"), serverOutput.join(""));
  browser?.stop();
  if (process.platform === "win32") spawnSync("taskkill", ["/pid", String(next.pid), "/T", "/F"], { stdio: "ignore" });
  else next.kill("SIGTERM");
  fake.server.close();
  for (const [file, content] of restorable) if (readFileSync(file, "utf8") !== content) writeFileSync(file, content);
  rmSync(join(ADMIN, ".next-e2e"), { recursive: true, force: true });
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  process.exit(failed.length || exitCode ? 1 : 0);
}
