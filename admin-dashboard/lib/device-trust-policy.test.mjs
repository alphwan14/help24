import { test } from "node:test";
import assert from "node:assert/strict";
import {
  TRUSTED_SIGN_IN_LIMIT_MS,
  UNLOCK_IDLE_MS,
  UNLOCK_MAX_MS,
  decideSession,
  safeNext,
} from "./device-trust-policy.ts";
import { ABSOLUTE_LIMIT_MS, IDLE_LIMIT_MS } from "./session-limits.ts";
import { readDevice, readUnlock, signClaim, writeDevice, writeUnlock } from "./device-trust.ts";

const NOW = Date.parse("2026-12-14T12:00:00Z");
const H = 3600e3;
const ME = "11111111-1111-1111-1111-111111111111";
const device = { v: 1, s: ME, c: "cred-1", k: "key", t: NOW - 10 * 24 * H };
const unlock = (u, a) => ({ v: 1, s: ME, c: "cred-1", u, a });

test("the trusted limits never go past the normal ones", () => {
  assert.equal(UNLOCK_MAX_MS, ABSOLUTE_LIMIT_MS);
  assert.equal(UNLOCK_IDLE_MS, IDLE_LIMIT_MS);
});

test("no trusted phone: the normal 12-hour limit, unchanged", () => {
  assert.deepEqual(decideSession({ userId: ME, signedIn: NOW - 2 * H, device: null, unlock: null, now: NOW }), { trusted: false, expired: false });
  assert.deepEqual(decideSession({ userId: ME, signedIn: NOW - 13 * H, device: null, unlock: null, now: NOW }), { trusted: false, expired: true });
});

test("another admin's passkey on this phone does not count", () => {
  const other = { ...device, s: "22222222-2222-2222-2222-222222222222" };
  const v = decideSession({ userId: ME, signedIn: NOW - 13 * H, device: other, unlock: unlock(NOW, NOW), now: NOW });
  assert.deepEqual(v, { trusted: false, expired: true });
});

test("trusted: a sign-in from days ago is fine, but not past 30 days", () => {
  const open = decideSession({ userId: ME, signedIn: NOW - 5 * 24 * H, device, unlock: unlock(NOW - H, NOW - 5 * 60e3), now: NOW });
  assert.equal(open.trusted && !open.expired && !open.locked, true);
  const old = decideSession({ userId: ME, signedIn: NOW - TRUSTED_SIGN_IN_LIMIT_MS - 1, device, unlock: unlock(NOW, NOW), now: NOW });
  assert.deepEqual(old, { trusted: true, expired: true });
});

test("trusted: 30 idle minutes lock it", () => {
  const v = decideSession({ userId: ME, signedIn: NOW - 3 * 24 * H, device, unlock: unlock(NOW - H, NOW - 31 * 60e3), now: NOW });
  assert.deepEqual(v, { trusted: true, expired: false, locked: true });
});

test("trusted: 12 hours after an unlock it locks, however busy", () => {
  const v = decideSession({ userId: ME, signedIn: NOW - 3 * 24 * H, device, unlock: unlock(NOW - 12 * H - 1, NOW - 1000), now: NOW });
  assert.deepEqual(v, { trusted: true, expired: false, locked: true });
});

test("trusted: hours away from the app (the reported problem) means a lock, not a sign-out", () => {
  const v = decideSession({ userId: ME, signedIn: NOW - 20 * H, device, unlock: unlock(NOW - 6 * H, NOW - 5 * H), now: NOW });
  assert.deepEqual(v, { trusted: true, expired: false, locked: true });
});

test("trusted: activity renews the idle window at most once a minute", () => {
  const quiet = decideSession({ userId: ME, signedIn: NOW - H, device, unlock: unlock(NOW - H, NOW - 30e3), now: NOW });
  assert.equal(quiet.trusted && !quiet.expired && !quiet.locked && quiet.renew, null);
  const moved = decideSession({ userId: ME, signedIn: NOW - H, device, unlock: unlock(NOW - H, NOW - 5 * 60e3), now: NOW });
  assert.equal(moved.trusted && !moved.expired && !moved.locked && moved.renew?.a, NOW);
  assert.equal(moved.trusted && !moved.expired && !moved.locked && moved.renew?.u, NOW - H, "the 12-hour cap still counts from the unlock");
});

test("trusted: straight after typing a password, no fingerprint is asked for", () => {
  const v = decideSession({ userId: ME, signedIn: NOW - 2 * 60e3, device, unlock: unlock(NOW - 3 * 24 * H, NOW - 3 * 24 * H), now: NOW });
  assert.equal(v.trusted && !v.expired && !v.locked, true);
  assert.deepEqual(v.trusted && !v.expired && !v.locked && v.renew, { v: 1, s: ME, c: "cred-1", u: NOW - 2 * 60e3, a: NOW });
});

test("trusted: a sign-in over 30 minutes old does not reopen a locked console", () => {
  const v = decideSession({ userId: ME, signedIn: NOW - 31 * 60e3, device, unlock: null, now: NOW });
  assert.deepEqual(v, { trusted: true, expired: false, locked: true });
});

test("an unlock for another passkey or person does not open it", () => {
  const wrongCred = { ...unlock(NOW, NOW), c: "cred-2" };
  assert.deepEqual(decideSession({ userId: ME, signedIn: NOW - 2 * H, device, unlock: wrongCred, now: NOW }), { trusted: true, expired: false, locked: true });
});

test("safeNext stays inside the console", () => {
  assert.equal(safeNext("/dashboard/payments?tab=open"), "/dashboard/payments?tab=open");
  assert.equal(safeNext("https://evil.example"), "/dashboard");
  assert.equal(safeNext("//evil.example/dashboard"), "/dashboard");
  assert.equal(safeNext(null), "/dashboard");
});

test("signed cookies: round trip, tamper, and no swapping one kind for another", async () => {
  process.env.ADMIN_DEVICE_SECRET = "x".repeat(40);
  const token = await writeDevice(device);
  assert.deepEqual(await readDevice(token), device);

  const [payload, sig] = token.split(".");
  const forged = Buffer.from(JSON.stringify({ ...device, s: "attacker" })).toString("base64url");
  assert.equal(await readDevice(`${forged}.${sig}`), null);
  assert.equal(await readDevice(`${payload}.${sig.slice(0, -2)}AA`), null);

  // A valid device cookie is not a valid unlock cookie.
  assert.equal(await readUnlock(token), null);
  const u = await writeUnlock(unlock(NOW, NOW));
  assert.deepEqual(await readUnlock(u), unlock(NOW, NOW));

  // Only version 1 claims are read.
  assert.equal(await readDevice(await signClaim("h24_device", { ...device, v: 2 })), null);
  assert.equal(await readDevice(undefined), null);
  assert.equal(await readDevice("garbage"), null);
});
