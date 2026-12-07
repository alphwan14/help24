# help24-backup-watch

Makes sure the nightly database backup (`.github/workflows/db-backup.yml`) actually happens.

## Why it exists

GitHub's own schedule is not dependable. On 2026-12-05 it never fired at all. GitHub emails only about runs that **fail**, never about a run that never starts, so a missed night was silent.

## What it does

Times are in UTC, run by Cloudflare's scheduler.

| Cron | Nairobi | What happens |
|---|---|---|
| `47 0 * * *` | 03:47 | If R2 has no backup for today, it starts the workflow through the GitHub API. GitHub's own 00:17 schedule stays on as the first attempt. |
| `0 4 * * *` | 07:00 | If there is still no backup for today, it starts the workflow once more **and emails `alphwan14@gmail.com`**. The email gives the newest backup that does exist, its age, and what GitHub said. |

It sends no email when all is well. If the watch itself crashes, it emails that too.

**No public surface:** no routes, no workers.dev URL and no preview URLs.

## Bindings

| Name | What |
|---|---|
| `BACKUPS` | R2 bucket `help24-db-backups`. The code only lists objects. |
| `ALERT_EMAIL` | `send_email`, locked to `alphwan14@gmail.com`. That address was verified in Email Routing on 2026-09-12. |
| `GITHUB_DISPATCH_TOKEN` | Secret, see below. |

## Deploy

Run from this folder, with wrangler signed in to Alphwan14's account (check with `npx wrangler whoami`):

```
npm test             # logic tests, no Cloudflare needed
npx wrangler deploy
```

## The GitHub token (owner)

The token needs exactly these settings, and it can do nothing except start workflow runs in this one repository. Create it at **github.com → Settings → Developer settings → Personal access tokens → Fine-grained tokens → Generate new token**:

| Setting | Value |
|---|---|
| Name | `help24-backup-watch` |
| Expiration | 1 year; put a reminder in your calendar |
| Resource owner | `alphwan14` |
| Repository access | **Only select repositories** → `alphwan14/help24` |
| Permissions → Repository → **Actions** | **Read and write** (Metadata: read is added automatically) |

Then, from this folder, in your own terminal, run the command below. Wrangler prompts for the token; paste it.

```
npx wrangler secret put GITHUB_DISPATCH_TOKEN
```

**"403 Resource not accessible by personal access token"** in an alert email means the token exists but Actions is set to *Read*, not *Read and write* (this happened on 2026-12-07). Fix it by editing the token. The token value stays the same, so the Worker needs no change.

**When it expires:** if the Worker ever needs to start a backup with an expired token, the alert email says "GitHub refused: 401 ... make a new one". Create a new token the same way and run `secret put` again.

## Test after a change

1. Deploy once with an extra, temporary cron a few minutes ahead, for example `crons = ["47 0 * * *", "0 4 * * *", "25 14 * * *"]`. Any cron that is not one of the two real ones runs the **self-test**: it starts a real backup and sends `Help24 backup watch: test email`.
2. Confirm that a new run appears under Actions → Database backup (event `workflow_dispatch`), and that the email arrived. **Check spam the first time**, and mark it "Not spam".
3. Deploy again without the temporary cron.

Logs: `npx wrangler tail help24-backup-watch`, or in the dashboard under Workers → help24-backup-watch → Logs.
