// npm run audit:mobile
//
// Every dashboard page on a phone, in light and in dark: a real Next.js dev
// server and a real browser (e2e/browser.mjs) against e2e/fake-stack.mjs, as
// in e2e/run.mjs, so NOTHING here reaches production.
//
// For each page it reports what a person on a 360 px phone would trip over:
//   overflow   the page (or <main>) scrolls sideways
//   offscreen  an element that pokes past the screen edge, outside any
//              sideways-scrolling container (a wide table inside its own
//              scroller is fine; a filter row pushing the page wider is not)
//   popover    each picker (anything with aria-haspopup) is opened, and its
//              menu must sit wholly on screen
//   contrast   text whose colour is too close to the background behind it
//              (below 3:1), which is how "Everyone" went unreadable in dark
//
// Screenshots go to e2e/.artifacts/mobile/<theme>/. Exit code 1 when anything
// is reported, so it can gate a change.
import { spawn } from "node:child_process";
import { mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { launchBrowser } from "./browser.mjs";
import { startFakeStack } from "./fake-stack.mjs";

const ADMIN = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const OUT = join(ADMIN, "e2e", ".artifacts", "mobile");
const FAKE_PORT = 54398, APP_PORT = 3102, CDP_PORT = 9334;
const APP = `http://localhost:${APP_PORT}`;
const WIDTH = 360, HEIGHT = 780;
const ALICE = "alice@help24.test", ALICE_PW = "Initial-pass-1";

/** Every dashboard page without a dynamic segment. */
function routes() {
  const found = [];
  const walk = (dir, url) => {
    for (const e of readdirSync(dir, { withFileTypes: true })) {
      if (e.isDirectory()) {
        if (e.name.startsWith("[") || e.name.startsWith("_")) continue;
        walk(join(dir, e.name), `${url}/${e.name.replace(/^\(.*\)$/, "")}`.replace(/\/+/g, "/"));
      } else if (e.name === "page.tsx") found.push(url);
    }
  };
  walk(join(ADMIN, "app", "dashboard"), "/dashboard");
  const pages = found.filter((r) => r !== "/dashboard").sort();
  // The period picker again with its narrowest label ("Today"): the menu ran
  // off the left edge under that one, and fit under the wider ones.
  const narrow = pages.filter((r) => /overview\/(growth|geography|revenue)$/.test(r)).map((r) => `${r}?period=today`);
  return [...pages, ...narrow];
}

rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });
const restorable = ["tsconfig.json", "next-env.d.ts"].map((f) => [join(ADMIN, f), readFileSync(join(ADMIN, f), "utf8")]);

const fake = await startFakeStack({ port: FAKE_PORT, siteUrl: APP, redirectAllowList: [`${APP}/auth/callback`], templatesDir: join(ADMIN, "supabase-auth-emails", "html") });
fake.addAuthUser(ALICE, ALICE_PW);
fake.addPerson(ALICE, "admin");
fake.linkByEmail(ALICE);
fake.addArbitrationAdmin(ALICE, "Alice Wanjiru", "super_admin", true);
// A few long rows, so lists and tables have something to lay out.
const now = Date.now();
const iso = (d) => new Date(now - d * 86400000).toISOString();
fake.setTable("users", Array.from({ length: 6 }, (_, i) => ({
  id: `user-${i}-with-a-rather-long-firebase-uid-0123456789`, name: i % 2 ? "Wanjiku Mwangi-Otieno Kamau" : "Ben", email: `someone.with.a.long.address${i}@example-domain.co.ke`,
  phone: "+254712345678", role: "user", created_at: iso(i), last_active_at: iso(i), status: "active", location: "Makongeni, Thika, Kiambu County",
})));
fake.setTable("posts", Array.from({ length: 6 }, (_, i) => ({
  id: `00000000-0000-4000-8000-00000000000${i}`, title: "Looking for an experienced person in drone management and aerial photography", type: i % 2 ? "request" : "offer",
  category: "Photography", location: "Baba Dogo, Nairobi", status: "open", created_at: iso(i), budget: 25000, user_id: `user-${i}`, images: [], description: "x".repeat(200),
})));

const serverOutput = [];
const next = spawn(process.execPath, [join(ADMIN, "node_modules/next/dist/bin/next"), "dev", "--port", String(APP_PORT)], {
  cwd: ADMIN,
  env: {
    ...process.env,
    NEXT_PUBLIC_SUPABASE_URL: fake.origin, NEXT_PUBLIC_SUPABASE_ANON_KEY: "fake-anon-key", SUPABASE_SERVICE_ROLE_KEY: "fake-service-key",
    BACKEND_URL: fake.origin, NEXT_PUBLIC_BACKEND_URL: fake.origin,
    NEXT_PUBLIC_GOOGLE_GSI_SRC: `${fake.origin}/gsi/client`, NEXT_PUBLIC_GOOGLE_CLIENT_ID: "fake-client.apps.googleusercontent.com",
    NEXT_DIST_DIR: ".next-mobile", NEXT_TELEMETRY_DISABLED: "1",
  },
  stdio: ["ignore", "pipe", "pipe"],
});
next.stdout.on("data", (d) => serverOutput.push(String(d)));
next.stderr.on("data", (d) => serverOutput.push(String(d)));

/** Runs in the page: everything that would trouble a phone user. */
const MEASURE = `(() => {
  const W = innerWidth, out = { overflow: [], offscreen: [], contrast: [] };
  const doc = document.documentElement, main = document.querySelector("main");
  if (doc.scrollWidth > W + 1) out.overflow.push("page " + doc.scrollWidth + "px wide");
  if (main && main.scrollWidth > main.clientWidth + 1) out.overflow.push("main " + main.scrollWidth + "px wide in " + main.clientWidth);
  const label = (el) => {
    const t = (el.innerText || el.getAttribute("aria-label") || "").trim().replace(/\\s+/g, " ").slice(0, 50);
    const c = (typeof el.className === "string" ? el.className : "").split(" ").slice(0, 6).join(" ");
    return el.tagName.toLowerCase() + (c ? "." + c : "") + (t ? ' "' + t + '"' : "");
  };
  const scrolls = (el) => { for (let p = el.parentElement; p && p !== main && p !== document.body; p = p.parentElement) { const o = getComputedStyle(p).overflowX; if (o === "auto" || o === "scroll" || o === "hidden" || o === "clip") return true; } return false; };
  const visible = (el, r) => r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== "hidden" && !el.closest("[aria-hidden=true], .sr-only, nav[aria-label=Console]");
  const seen = new Set();
  for (const el of document.querySelectorAll("main *, [role=listbox], [role=menu], [role=dialog]")) {
    const r = el.getBoundingClientRect();
    if (!visible(el, r)) continue;
    if ((r.right > W + 1 || r.left < -1) && !scrolls(el)) {
      let top = el; while (top.parentElement && seen.has(top.parentElement)) top = top.parentElement;
      seen.add(el);
      if (top === el) out.offscreen.push(label(el) + " [" + Math.round(r.left) + ".." + Math.round(r.right) + "]");
    }
  }
  // Contrast: text colour against the first opaque background behind it.
  const rgb = (s) => { const m = s.match(/[\\d.]+/g); return m ? m.map(Number) : null; };
  const lum = ([r, g, b]) => { const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }; return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b); };
  const bgOf = (el) => { for (let p = el; p; p = p.parentElement) { const c = rgb(getComputedStyle(p).backgroundColor); if (c && (c.length < 4 || c[3] > 0.9)) return c; } return [255, 255, 255]; };
  const done = new Set();
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  for (let n = walker.nextNode(); n; n = walker.nextNode()) {
    const el = n.parentElement; if (!el || done.has(el) || !n.textContent.trim()) continue; done.add(el);
    const r = el.getBoundingClientRect(); if (!visible(el, r)) continue;
    const st = getComputedStyle(el); if (Number(st.opacity) < 0.95 || el.closest("[disabled], [aria-disabled=true]")) continue;
    const fg = rgb(st.color), bg = bgOf(el); if (!fg) continue;
    const a = lum(fg), b = lum(bg), ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    if (ratio < 3) out.contrast.push(label(el) + " " + ratio.toFixed(2) + ":1");
  }
  return out;
})()`;

const report = [];
let browser = null;
try {
  for (let i = 0; ; i++) {
    try { if ((await fetch(`${APP}/login`, { redirect: "manual" })).status === 200) break; } catch {}
    if (i > 360) throw new Error("next dev never became ready");
    await sleep(500);
  }
  browser = await launchBrowser({ profileDir: join(OUT, "profile"), port: CDP_PORT });
  const pg = browser.page;
  const { goto, fill, click, evaluate, send, waitFor } = pg;
  await send("Emulation.setDeviceMetricsOverride", { width: WIDTH, height: HEIGHT, deviceScaleFactor: 2, mobile: true });
  await send("Emulation.setTouchEmulationEnabled", { enabled: true });

  await goto(`${APP}/login`);
  await fill("input[type=email]", ALICE);
  await fill("input[autocomplete=current-password]", ALICE_PW);
  await click("form button[type=submit]");
  await waitFor("location.pathname.startsWith('/dashboard')", "sign-in", 120000);

  for (const theme of ["light", "dark"]) {
    await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: theme }] });
    mkdirSync(join(OUT, theme), { recursive: true });
    for (const route of routes()) {
      const name = route.slice("/dashboard/".length).replace(/[/?=]/g, "_") || "root";
      try {
        await goto(`${APP}${route}`);
        // Server pages stream; give data and fonts a moment to land.
        await sleep(1800);
        await waitFor("!!document.documentElement && document.readyState === 'complete'", "page");
        await evaluate(`(document.documentElement.removeAttribute("data-theme"), true)`);
        const found = await evaluate(MEASURE);
        await pg.shot(join(OUT, theme, `${name}.png`));
        // Every picker on the page, opened one at a time.
        const PICKERS = `[...document.querySelectorAll("[aria-haspopup]")].filter(e => e.offsetParent && !e.closest("nav[aria-label=Console]"))`;
        const pickers = await evaluate(`${PICKERS}.length`);
        const popovers = [];
        for (let k = 0; k < pickers; k++) {
          await evaluate(`(() => { const el = ${PICKERS}[${k}]; el.scrollIntoView({ block: "center" }); el.click(); return true; })()`);
          await sleep(400);
          // Off the screen, or cut off by a container that clips (a scroll
          // box: on a phone <main> is one).
          const bad = await evaluate(`[...document.querySelectorAll("[role=listbox], [role=menu], [role=dialog]")].filter(e => e.getClientRects().length).map(e => {
            const r = e.getBoundingClientRect(), name = e.getAttribute("aria-label") || e.getAttribute("role");
            const box = (q) => "[" + [q.left, q.top, q.right, q.bottom].map(Math.round).join(",") + "]";
            if (r.left < -1 || r.right > innerWidth + 1 || r.bottom > innerHeight + 1 || r.top < -1) return name + " off screen " + box(r) + " in " + innerWidth + "x" + innerHeight;
            for (let p = e.parentElement; p && p !== document.body; p = p.parentElement) {
              const st = getComputedStyle(p);
              if (st.overflowX === "visible" && st.overflowY === "visible") continue;
              const c = p.getBoundingClientRect();
              if (r.left < c.left - 1 || r.right > c.right + 1 || r.top < c.top - 1 || r.bottom > c.bottom + 1) return name + " cut off by " + p.tagName.toLowerCase() + " " + box(c) + ", menu " + box(r);
            }
            return null;
          }).filter(Boolean)`);
          popovers.push(...bad);
          await pg.shot(join(OUT, theme, `${name}__picker${k}.png`));
          await send("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
          await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
          await sleep(150);
        }
        report.push({ theme, route, ...found, popover: popovers });
      } catch (e) {
        report.push({ theme, route, error: String(e.message ?? e) });
      }
    }
  }
} finally {
  browser?.stop();
  next.kill();
  await fake.stop?.();
  for (const [path, text] of restorable) writeFileSync(path, text);
}

writeFileSync(join(OUT, "report.json"), JSON.stringify(report, null, 2));
let problems = 0;
for (const r of report) {
  const lines = [
    ...(r.error ? [`error: ${r.error}`] : []),
    ...(r.overflow ?? []).map((x) => `overflow: ${x}`),
    ...(r.offscreen ?? []).map((x) => `offscreen: ${x}`),
    ...(r.popover ?? []).map((x) => `popover: ${x}`),
    ...(r.contrast ?? []).map((x) => `contrast: ${x}`),
  ];
  if (!lines.length) continue;
  problems += lines.length;
  console.log(`\n[${r.theme}] ${r.route}`);
  for (const l of lines) console.log(`  ${l}`);
}
console.log(`\n${report.length} page views, ${problems} problem(s). Screenshots: ${OUT}`);
process.exit(problems ? 1 : 0);
