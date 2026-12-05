// help24-backup-watch: makes sure the nightly database backup happens.
//
// GitHub's own schedule (00:17 UTC) is not dependable: on 2026-12-05 it never
// fired, and GitHub sends no email for a run that never starts. This Worker,
// on Cloudflare's scheduler:
//   00:47 UTC  starts the backup workflow if R2 has no backup for today yet;
//   04:00 UTC  if there is still none, starts it once more AND emails the owner.
// It has no routes and no workers.dev URL: nothing on the internet can call it.
//
// Bindings (wrangler.toml): BACKUPS (R2, read for listing only),
// ALERT_EMAIL (send_email, locked to the owner's verified address).
// Secret: GITHUB_DISPATCH_TOKEN, a fine-grained token that can only run
// workflows in this one repository (Actions: read and write).

import { EmailMessage } from 'cloudflare:email';
import { decide, emailFor, newestBackup, rawEmail, recentMonthPrefixes, todayPrefix, utcParts } from './logic.js';

async function listKeys(bucket, prefix) {
  const keys = [];
  let cursor;
  do {
    const page = await bucket.list({ prefix, cursor });
    for (const o of page.objects) if (o.size > 0) keys.push(o.key);
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return keys;
}

async function dispatchBackup(env) {
  if (!env.GITHUB_DISPATCH_TOKEN) return { ok: false, status: 'no token', detail: 'GITHUB_DISPATCH_TOKEN is not set on the Worker.' };
  const res = await fetch(`https://api.github.com/repos/${env.GITHUB_REPO}/actions/workflows/${env.WORKFLOW_FILE}/dispatches`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${env.GITHUB_DISPATCH_TOKEN}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'help24-backup-watch',
    },
    body: JSON.stringify({ ref: 'main' }),
  });
  if (res.status === 204) return { ok: true, status: 204, detail: '' };
  const detail = (await res.text()).slice(0, 200);
  return { ok: false, status: res.status, detail: res.status === 401 ? `${detail} (the token has probably expired: make a new one)` : detail };
}

async function sendEmail(env, subject, text) {
  const raw = rawEmail({ from: env.ALERT_FROM, to: env.ALERT_TO, subject, text });
  await env.ALERT_EMAIL.send(new EmailMessage(env.ALERT_FROM, env.ALERT_TO, raw));
}

async function run(cron, env) {
  const now = new Date();
  const { iso } = utcParts(now);
  const todays = await listKeys(env.BACKUPS, todayPrefix(now));
  const plan = decide(cron, todays.length > 0);
  console.log(JSON.stringify({ cron, iso, backupsToday: todays.length, plan }));
  if (!plan.dispatch && !plan.alert) return;

  const dispatchResult = plan.dispatch ? await dispatchBackup(env) : null;
  if (dispatchResult) console.log(JSON.stringify({ dispatch: dispatchResult.status }));
  if (!plan.alert) return;

  const keys = [];
  for (const p of recentMonthPrefixes(now)) keys.push(...(await listKeys(env.BACKUPS, p)));
  const { subject, text } = emailFor({
    selfTest: plan.selfTest, iso, now, dispatchResult, repo: env.GITHUB_REPO, newest: newestBackup(keys),
  });
  await sendEmail(env, subject, text);
  console.log(JSON.stringify({ emailed: subject }));
}

export default {
  async scheduled(controller, env, ctx) {
    ctx.waitUntil(
      run(controller.cron, env).catch(async (e) => {
        console.error('backup watch failed', e);
        // The watch failing must not be silent either.
        await sendEmail(env, 'Help24 backup watch failed', `The backup watch itself failed (${controller.cron}):\n\n${e && e.message}`).catch(() => {});
      }),
    );
  },
};
