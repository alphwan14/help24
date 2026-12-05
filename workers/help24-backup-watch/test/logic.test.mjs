import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DISPATCH_CRON, WATCH_CRON, ageText, backupTime, decide, emailFor, newestBackup, rawEmail, recentMonthPrefixes, todayPrefix,
} from '../src/logic.js';
import { readFileSync } from 'node:fs';

test('crons in wrangler.toml match the code', () => {
  const toml = readFileSync(new URL('../wrangler.toml', import.meta.url), 'utf8');
  const crons = JSON.parse(/crons\s*=\s*(\[[^\]]*\])/.exec(toml)[1]);
  assert.deepEqual(crons, [DISPATCH_CRON, WATCH_CRON]);
});

test("today's prefix matches the key package-upload.sh writes", () => {
  const now = new Date('2026-12-05T04:00:00Z');
  const key = 'daily/2026/12/help24-20261205T041513Z.tar.age';
  assert.ok(key.startsWith(todayPrefix(now)));
  assert.ok(!'daily/2026/12/help24-20261204T144934Z.tar.age'.startsWith(todayPrefix(now)));
});

test('UTC, not Nairobi time, decides the day', () => {
  // 02:00 Nairobi on the 6th is still the 5th in UTC.
  assert.equal(todayPrefix(new Date('2026-12-05T23:00:00Z')), 'daily/2026/12/help24-20261205');
});

test('month prefixes roll over the year', () => {
  assert.deepEqual(recentMonthPrefixes(new Date('2027-01-01T04:00:00Z')), ['daily/2027/01/', 'daily/2026/12/']);
});

test('newest backup wins; non-backup keys are ignored', () => {
  const n = newestBackup([
    'daily/2026/12/help24-20261204T142838Z.tar.age',
    'daily/2026/12/help24-20261205T041513Z.tar.age',
    'daily/2026/12/notes.txt',
  ]);
  assert.equal(n.key, 'daily/2026/12/help24-20261205T041513Z.tar.age');
  assert.equal(backupTime('nope'), null);
  assert.equal(newestBackup([]), null);
});

test('decisions', () => {
  assert.deepEqual(decide(DISPATCH_CRON, true), { dispatch: false, alert: false });
  assert.deepEqual(decide(DISPATCH_CRON, false), { dispatch: true, alert: false });
  assert.deepEqual(decide(WATCH_CRON, true), { dispatch: false, alert: false });
  assert.deepEqual(decide(WATCH_CRON, false), { dispatch: true, alert: true });
  assert.equal(decide('9 9 * * *', true).selfTest, true);
});

test('age text', () => {
  const now = new Date('2026-12-05T04:00:00Z');
  assert.equal(ageText(new Date('2026-12-04T14:00:00Z'), now), '14 h');
  assert.equal(ageText(new Date('2026-12-01T04:00:00Z'), now), '4 days');
});

test('alert email says what is missing, what was tried and what to do', () => {
  const now = new Date('2026-12-06T04:00:00Z');
  const e = emailFor({
    iso: '2026-12-06', now, repo: 'alphwan14/help24',
    newest: { key: 'daily/2026/12/help24-20261205T041513Z.tar.age', time: new Date('2026-12-05T04:15:13Z') },
    dispatchResult: { ok: false, status: 401, detail: 'Bad credentials' },
  });
  assert.equal(e.subject, 'Help24 backup missing for 2026-12-06');
  assert.match(e.text, /help24-20261205T041513Z\.tar\.age \(24 h old\)/);
  assert.match(e.text, /GitHub refused: 401 Bad credentials/);
  assert.match(e.text, /actions\/workflows\/db-backup\.yml/);
  assert.doesNotMatch(e.subject + e.text, /—/, 'no em dashes');
});

test('raw email is well formed', () => {
  const raw = rawEmail({ from: 'backups@help24.co.ke', to: 'alphwan14@gmail.com', subject: 'S', text: 'a\nb', now: new Date('2026-12-05T04:00:00Z'), id: 'x' });
  assert.match(raw, /^From: Help24 backups <backups@help24\.co\.ke>\r\nTo: alphwan14@gmail\.com\r\nSubject: S\r\n/);
  assert.match(raw, /Message-ID: <x@help24\.co\.ke>\r\n/);
  assert.match(raw, /\r\n\r\na\r\nb\r\n$/);
});
