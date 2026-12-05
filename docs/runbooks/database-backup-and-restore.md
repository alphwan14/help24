# Database backup and restore

## What runs every night

`.github/workflows/db-backup.yml` runs at **03:17 Nairobi** (00:17 UTC) on GitHub's servers. You can also start it by hand.

1. **Dump.** It logs in as `help24_backup`, a read-only login, and dumps the Help24 schemas (`public`, `identity`, `auth`, `storage`, `supabase_migrations`) in one consistent snapshot. In the same snapshot it records a fingerprint of every table: the row count plus an md5 of every row.
2. **Restore drill.** It restores that dump into a **stock PostgreSQL 17** container on the same runner, fingerprints the copy, and **requires every table to match production exactly**. A backup that does not restore is never uploaded.
3. **Encrypt and upload.** It encrypts the backup with `age`, using your public key only, and uploads it to Cloudflare R2 under `daily/YYYY/MM/`. On the 1st of each month it also stores a copy under `monthly/YYYY/`.
4. **Schema drift check.** It compares the live schema with `supabase/schema/baseline.sql`.

**Where the data can exist:**
- Unencrypted, only inside the runner, which is deleted when the job ends.
- Everywhere else, encrypted. **Only your private key can decrypt it, and that key is never on GitHub.**

**What the logs show:** the repository is public, so the job never prints data, row counts or hashes. A run tells you only "passed" or "failed, and which tables".

**Targets:**

| | Target |
|---|---|
| Data loss (RPO) | at most 24 hours |
| Restore into plain PostgreSQL | measured every night; see `restore_seconds` in the manifest inside each backup |

**Not covered yet:**
- **Files in Supabase Storage** (photos, chat attachments, dispute evidence, about 42 MB). The database rows that point to them are covered. A file backup is the next step.
- **Firebase Auth accounts.** Google holds these. They can be exported with `firebase auth:export` if ever needed.

---

## One-time setup (owner)

Allow about 30 minutes. Steps 1 to 5 are things only you should do, because each one creates or handles a secret. Step 6 is where I take over.

> **This PC is shared.** Do steps 1 to 5 in your own browser session, and do not leave the private key file on this machine (step 1).

### 1. Create the encryption key

The backups are encrypted to this key. **If both copies of the private key are lost, every backup is unreadable.** If the key leaks, anyone holding a backup file can read it.

In PowerShell:

```powershell
winget install --id FiloSottile.age -e
# open a NEW PowerShell window so `age` is on PATH, then:
age-keygen -o help24-backup-key.txt
```

The command prints `Public key: age1...`.

> **Done 2026-12-04.** age 1.4.0 made a **post-quantum** key:
> - The public key starts `age1pq1` and is about 1,960 characters long.
> - The private key line starts `AGE-SECRET-KEY-PQ-1`.
> - Restoring needs age 1.3 or newer. `scripts/db/install-age.sh` installs 1.4.0.
> - **This PC's Smart App Control blocks `age.exe`** (but not `age-keygen.exe`), so decryption here happens inside Docker. See "Get and decrypt a backup" below.

- **Copy that public key**; it goes into GitHub in step 5. The public key is not secret.
- **The file `help24-backup-key.txt` is the private key.** Store it in two places:
  - your password manager (as a secure note or attachment), and
  - an offline copy, either a USB stick kept somewhere safe or a printout.
- **Then delete it from this PC:**

  ```powershell
  Remove-Item .\help24-backup-key.txt
  ```

### 2. Create the R2 bucket

1. Open dash.cloudflare.com and make sure you are in **your** account, the one that holds `help24.co.ke`.
2. Go to **R2 Object Storage → Create bucket**.
   - Name: `help24-db-backups`
   - Location: **Automatic**. Do not choose a jurisdiction; the upload script uses the standard endpoint.
3. Open the bucket → **Settings → Object lifecycle rules → Add rule**, and add two rules:
   - Prefix `daily/`: delete objects **40 days** after upload.
   - Prefix `monthly/`: delete objects **400 days** after upload.
4. **Settings → Bucket lock rules:** all objects, **35 days**. Even a stolen upload token cannot delete or overwrite a backup younger than 35 days. Daily expiry is 40 days, so expiry never collides with the lock.

> **Done 2026-12-04, and verified with `wrangler r2 bucket lifecycle list` and `lock list`:**
> - Lock "Daily backups": all objects, 35 days.
> - Lifecycle rules: `expire-daily` (`daily/`, 40 days) and `expire-monthly` (`monthly/`, 400 days).
> - Plus Cloudflare's default rule that aborts incomplete multipart uploads.

### 3. Create the R2 upload token

1. Go to **R2 Object Storage → Manage API tokens → Create API token**.
2. Set it up as follows:
   - Permission: **Object Read & Write**.
   - **Specify bucket(s):** `help24-db-backups` only.
   - TTL: forever.
3. Click **Create**, then copy three values: **Access Key ID**, **Secret Access Key** (shown once), and the **Account ID** (on the R2 overview page).

### 4. Create the read-only backup login in Supabase

1. Open **Supabase dashboard → project `help24` → SQL Editor → New query**.
2. Paste the contents of `scripts/db/create-backup-role.sql`.
3. Replace `REPLACE_WITH_A_LONG_RANDOM_PASSWORD` with a long random password from your password manager.
   - Make it 40 or more characters.
   - Avoid `@ : / ? # %`.
   - Save it in the password manager as "Help24 backup DB login".
4. Click **Run**. The last result should be one row: `help24_backup | true | true`.

This login can read everything and change nothing (`default_transaction_read_only`).

### 5. Add the GitHub secrets

Go to github.com/alphwan14/help24 → **Settings → Secrets and variables → Actions**.

On the **Secrets** tab, click **New repository secret** five times:

| Name | Value |
|---|---|
| `SUPABASE_BACKUP_PASSWORD` | the password from step 4 |
| `AGE_RECIPIENTS` | the `age1...` public key from step 1 |
| `R2_ACCOUNT_ID` | from step 3 |
| `R2_ACCESS_KEY_ID` | from step 3 |
| `R2_SECRET_ACCESS_KEY` | from step 3 |

On the **Variables** tab, click **New repository variable**: name `R2_BUCKET`, value `help24-db-backups`.

Prefer the terminal? Run `gh secret set SUPABASE_BACKUP_PASSWORD` (and so on) in **your own** terminal. It prompts for the value, so the value never appears in your command history.

### 6. First run (hand this to Claude)

Once the PR with the workflow is merged, tell Claude "backup secrets are set". Claude will then:

1. Start the workflow: `gh workflow run db-backup.yml`.
2. Watch it, and fix anything the first real restore drill turns up. The drill is strict on purpose: any restore error fails the run.
3. Commit the first `supabase/schema/baseline.sql` from the run's `live-schema` artifact.
4. Confirm the encrypted file is in R2.

### 7. Make sure failures reach you

- **GitHub's schedule is not dependable.** On 2026-12-05 the 00:17 run never started, and GitHub sends no email for a run that never happens. The Cloudflare Worker `help24-backup-watch` (`workers/help24-backup-watch/`) covers both gaps:
  - At **03:47 Nairobi** it starts the backup if R2 has none for today.
  - At **07:00 Nairobi**, if there is still none, it retries once and **emails alphwan14@gmail.com**.

  It needs a GitHub token that can only run workflows in this repository; see its `DEPLOY.md`. **No email means a backup exists for that day.**
- GitHub emails failed **scheduled** runs to the person who last edited the workflow's schedule. Check **github.com → Settings → Notifications → Actions** is on.
- GitHub pauses scheduled workflows in public repositories after **60 days with no commits**, and emails a warning first. If that happens, open **Actions → Database backup → Enable workflow**.

---

## Restoring

All three paths start the same way.

### Get and decrypt a backup

On this PC, everything happens inside a throwaway Docker container. Windows blocks `age.exe` here, and the container needs no PostgreSQL tools on Windows either.

1. Go to **Cloudflare → R2 → `help24-db-backups` → `daily/<year>/<month>/`** and download the newest `help24-<timestamp>.tar.age`.
2. Copy the private key from your password manager into a new file `key.txt`. Copy **all** of it: the lines starting `#` and the line starting `AGE-SECRET-KEY-PQ-1`.
3. From the repository root:

   ```powershell
   docker run -d --name help24-restore -e POSTGRES_PASSWORD=localonly postgres:17
   docker cp scripts/db help24-restore:/scripts
   docker cp help24-<timestamp>.tar.age help24-restore:/tmp/backup.tar.age
   docker cp key.txt help24-restore:/tmp/key.txt
   Remove-Item key.txt
   docker exec help24-restore bash -c "bash /scripts/install-age.sh && mkdir -p /restore && age -d -i /tmp/key.txt /tmp/backup.tar.age | tar -x -C /restore && rm /tmp/key.txt && ls /restore"
   ```

The last line should list `help24.dump  fingerprint.tsv  manifest.txt  roles.txt  schema.sql`. **This is real personal data. Remove the container when you are done (below).**

On a computer where `age` runs normally, the plain way is `age -d -i key.txt -o help24.tar help24-<timestamp>.tar.age`, then `tar -xf help24.tar`.

### A. Restore into ordinary PostgreSQL (inspection, drills, rehearsing a move)

After "Get and decrypt", in the same container:

```powershell
docker exec -e DRILL_URL=postgres://postgres:localonly@localhost:5432/postgres `
  help24-restore bash /scripts/restore-drill.sh /restore
```

It ends with `Restore drill passed: N tables restored ... every row identical.` That is the same proof the nightly job gives.

To look around:

```powershell
docker exec -it help24-restore psql -U postgres help24_drill
```

When finished:

```powershell
docker rm -f help24-restore
Remove-Item help24-<timestamp>.tar.age
```

> If Docker would start WSL while a release build is running in WSL, wait. See the WSL build notes; starting a new WSL client has killed builds before.

### B. Production data damaged, project still fine

Examples: an accidental delete, or a bad migration.

**Do not restore over production wholesale.** Writes since the backup would be lost, including payments.

1. Restore into ordinary PostgreSQL (path A).
2. Compare the affected tables between the copy and production. Decide exactly which rows to put back.
3. Put them back with a targeted SQL script in one transaction. This is a production write, so it needs explicit approval, and for money tables it needs a dry run first.

Ask Claude to do steps 2 and 3 with you. The backup is the source; the decision about which rows to restore is yours.

### C. Project lost (Supabase project deleted or unrecoverable)

1. **Create a new Supabase project**, in eu-west-1 or eu-central-1 (next to Render).
2. **Restore Help24's schemas into it.** Supabase provides its own roles, `auth` and `storage`.

   ```bash
   pg_restore --dbname="$NEW_PROJECT_SESSION_POOLER_URL" --no-owner --role=postgres \
     --schema=public --schema=identity restore/help24.dump
   ```

   - Then restore admin and partner logins if needed: `--data-only --schema=auth --table=users --table=identities`.
   - Then apply the storage and Realtime section at the end of `restore/schema.sql`.
3. **Redeploy the Edge Function** `exchange-firebase-token`. Set its secrets: `APP_JWT_SECRET` (the **new** project's JWT secret), `FIREBASE_PROJECT_ID` and `SUPABASE_SERVICE_ROLE_KEY`.
4. **Point everything at the new project:**
   - Render: `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`.
   - Vercel, for the dashboard: `SUPABASE_URL` and the keys.
   - The `help24-img` and `help24-files` Workers.
   - The website (`help24_website/lib/provider-card.ts`).
   - **The app**: the URL and key in `mobile-app/lib/main.dart` and `lib/config/supabase_config.dart`, shipped as a Shorebird patch.
5. **Files** are not in this backup. Until file backups exist, photos and attachments from the lost project are gone.

Expect this to take hours, most of it the app patch. That is the reason for the separate Supabase Pro daily backups: they let Supabase restore **the same project**, keeping its URL.

---

## Maintenance

| Task | How |
|---|---|
| Rotate the DB password | generate `$pw` in PowerShell, then from the repo root run `$pw \| node scripts/db/rotate-backup-password.mjs`. It sends Supabase only the SCRAM hash, proves the new password logs in the way the workflow does, and only then updates the GitHub secret. Then `Remove-Variable pw`. Never type the plaintext into the SQL editor: it is kept in editor history and statement logs |
| Check a password without changing anything | `$pw \| node scripts/db/rotate-backup-password.mjs --check` |
| Rotate the encryption key | create a new key (step 1) and put **both** public keys in `AGE_RECIPIENTS`, separated by a space. Keep the old private key until the last backup encrypted to it has expired (400 days for monthly copies) |
| Revoke everything | `DROP ROLE help24_backup;` delete the R2 token; delete the GitHub secrets |
| Restore drill failed | the run log names the failing step and, for a mismatch, the tables. Nothing was uploaded that night; the previous nights' backups are untouched |
| Drift check failed | the backup succeeded. Production's schema differs from `supabase/schema/baseline.sql`. See `supabase/schema/README.md` |
