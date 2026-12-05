// Pure logic for the backup watch: no Cloudflare APIs, so it runs under
// `node --test` (see test/logic.test.mjs).

/** The two scheduled jobs. Must match [triggers] crons in wrangler.toml. */
export const DISPATCH_CRON = '47 0 * * *'; // 03:47 Nairobi: start the backup if GitHub's 00:17 run did not
export const WATCH_CRON = '0 4 * * *'; //     07:00 Nairobi: still nothing? retry once and email the owner

/** UTC date parts for `now`. */
export function utcParts(now) {
  const yyyy = String(now.getUTCFullYear());
  const mm = String(now.getUTCMonth() + 1).padStart(2, '0');
  const dd = String(now.getUTCDate()).padStart(2, '0');
  return { yyyy, mm, dd, iso: `${yyyy}-${mm}-${dd}` };
}

/**
 * R2 key prefix of any backup written on `now`'s UTC day. Matches the keys
 * scripts/db/package-upload.sh writes:
 * daily/YYYY/MM/help24-YYYYMMDDTHHMMSSZ.tar.age
 */
export function todayPrefix(now) {
  const { yyyy, mm, dd } = utcParts(now);
  return `daily/${yyyy}/${mm}/help24-${yyyy}${mm}${dd}`;
}

/** Month prefixes to search for the newest backup: this month, then last. */
export function recentMonthPrefixes(now) {
  const { yyyy, mm } = utcParts(now);
  const prev = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1));
  const p = utcParts(prev);
  return [`daily/${yyyy}/${mm}/`, `daily/${p.yyyy}/${p.mm}/`];
}

/** Time a backup key was written, from its name. null if the name is not a backup. */
export function backupTime(key) {
  const m = /help24-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\.tar\.age$/.exec(key || '');
  if (!m) return null;
  return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]));
}

/** The newest backup key among `keys`, or null. */
export function newestBackup(keys) {
  let best = null;
  for (const k of keys) {
    const t = backupTime(k);
    if (t && (!best || t > best.time)) best = { key: k, time: t };
  }
  return best;
}

/** "26 h" / "3 days" */
export function ageText(from, now) {
  const hours = Math.round((now - from) / 3_600_000);
  return hours < 48 ? `${hours} h` : `${Math.round(hours / 24)} days`;
}

/**
 * What a scheduled run should do.
 *   dispatch job: start a backup unless today's already exists.
 *   watch job:    if today's is missing, retry once AND alert.
 *   anything else is the one-off self-test used right after deployment.
 */
export function decide(cron, hasBackupToday) {
  if (cron === DISPATCH_CRON) return hasBackupToday ? { dispatch: false, alert: false } : { dispatch: true, alert: false };
  if (cron === WATCH_CRON) return hasBackupToday ? { dispatch: false, alert: false } : { dispatch: true, alert: true };
  return { selfTest: true, dispatch: true, alert: true };
}

/** A plain-text RFC 5322 message for Cloudflare's send_email binding. */
export function rawEmail({ from, to, subject, text, now = new Date(), id = crypto.randomUUID() }) {
  const body = text.replace(/\r?\n/g, '\r\n');
  return [
    `From: Help24 backups <${from}>`,
    `To: ${to}`,
    `Subject: ${subject}`,
    `Date: ${now.toUTCString()}`,
    `Message-ID: <${id}@help24.co.ke>`,
    'MIME-Version: 1.0',
    'Content-Type: text/plain; charset=utf-8',
    'Content-Transfer-Encoding: 8bit',
    '',
    body,
    '',
  ].join('\r\n');
}

/** Subject and body of the email for a run. */
export function emailFor({ selfTest, iso, newest, now, dispatchResult, repo }) {
  const latest = newest
    ? `Latest backup in R2: ${newest.key} (${ageText(newest.time, now)} old).`
    : 'No backup at all was found in R2 for this month or last month.';
  const retry = dispatchResult
    ? dispatchResult.ok
      ? 'I asked GitHub to run the backup now, and GitHub accepted the request. If it succeeds, a new file appears in R2 within about 5 minutes and no further email is sent.'
      : `I tried to ask GitHub to run the backup, but GitHub refused: ${dispatchResult.status} ${dispatchResult.detail}`.trim()
    : '';
  const runs = `https://github.com/${repo}/actions/workflows/db-backup.yml`;

  if (selfTest) {
    return {
      subject: 'Help24 backup watch: test email',
      text: [
        'This is the one-time test of the Help24 backup watch.',
        '',
        latest,
        retry,
        '',
        'From now on you only get an email from this address when a night passes with no backup.',
        '',
        `Backup runs: ${runs}`,
      ].join('\n'),
    };
  }
  return {
    subject: `Help24 backup missing for ${iso}`,
    text: [
      `No database backup for ${iso} (UTC) was in R2 at ${now.toISOString().slice(11, 16)} UTC.`,
      '',
      latest,
      retry,
      '',
      'What to do:',
      `1. Open ${runs} and look at the most recent run. A red run names the step that failed.`,
      '2. To run it by hand: Run workflow, branch main.',
      '3. The runbook is docs/runbooks/database-backup-and-restore.md.',
    ].join('\n'),
  };
}
