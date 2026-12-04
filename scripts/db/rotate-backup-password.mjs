#!/usr/bin/env node
// Rotates (or checks) the password of the read-only backup login help24_backup
// WITHOUT the password ever appearing in a command line, environment variable,
// file, log, shell history or output.
//
// Run it in the PowerShell window that holds the new password in $pw:
//
//   $pw | node scripts/db/rotate-backup-password.mjs            rotate
//   $pw | node scripts/db/rotate-backup-password.mjs --check    only test a password
//
// What "rotate" does, in order, stopping at the first failure:
//   1. Reads the password from stdin.
//   2. Computes its SCRAM-SHA-256 verifier LOCALLY (the hash PostgreSQL
//      stores; the same thing psql's \password sends). Only the verifier goes
//      to Supabase, so the plaintext cannot end up in the SQL editor history,
//      the Management API logs or the Postgres statement log.
//   3. ALTER ROLE help24_backup PASSWORD '<verifier>' via the linked Supabase
//      CLI (production write: this is the step you are approving by running it).
//   4. Logs in as help24_backup through the SAME pooler host, user format and
//      TLS mode the nightly workflow uses, and checks the session is read-only.
//   5. Only if 4 succeeded: writes the same password to the GitHub secret
//      SUPABASE_BACKUP_PASSWORD (gh reads it from stdin and encrypts it before
//      upload).
//
// The verifier is not the password and cannot be used to log in.

import { createHash, createHmac, pbkdf2Sync, randomBytes } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { writeFileSync, unlinkSync, mkdtempSync, rmdirSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const ROLE = 'help24_backup';
const PROJECT_REF = 'taohzhnvaitrpxcyjflq';
const REPO = 'alphwan14/help24';
const SECRET = 'SUPABASE_BACKUP_PASSWORD';
// Must match .github/workflows/db-backup.yml.
const POOLER = { host: 'aws-1-eu-west-1.pooler.supabase.com', port: 5432, database: 'postgres' };

/** PostgreSQL's SCRAM-SHA-256 verifier (RFC 5802 / 7677), as pg stores it. */
export function scramVerifier(password, salt = randomBytes(16), iterations = 4096) {
  const salted = pbkdf2Sync(Buffer.from(password, 'utf8'), salt, iterations, 32, 'sha256');
  const clientKey = createHmac('sha256', salted).update('Client Key').digest();
  const storedKey = createHash('sha256').update(clientKey).digest();
  const serverKey = createHmac('sha256', salted).update('Server Key').digest();
  return `SCRAM-SHA-256$${iterations}:${salt.toString('base64')}$${storedKey.toString('base64')}:${serverKey.toString('base64')}`;
}

function readStdin() {
  return new Promise((resolve, reject) => {
    if (process.stdin.isTTY) {
      reject(new Error('Pipe the password in: $pw | node scripts/db/rotate-backup-password.mjs'));
      return;
    }
    const chunks = [];
    process.stdin.on('data', (c) => chunks.push(c));
    process.stdin.on('end', () => resolve(Buffer.concat(chunks).toString('utf8').replace(/^\uFEFF/, '').replace(/\r?\n$/, '')));
    process.stdin.on('error', reject);
  });
}

function validate(pw) {
  if (pw.length < 24) throw new Error(`Password too short (${pw.length} characters; need 24+). Nothing was changed.`);
  if (!/^[\x21-\x7e]+$/.test(pw)) throw new Error('Password must be printable ASCII with no spaces. Nothing was changed.');
  if (/[@:/?#%'"\\]/.test(pw)) throw new Error('Password contains one of  @ : / ? # % \' " \\  . Generate another. Nothing was changed.');
  if (pw.includes('REPLACE_WITH')) throw new Error('That is the placeholder from the repo. Nothing was changed.');
}

async function tryLogin(pw, attempts = 6) {
  const pg = createRequire(join(ROOT, 'supabase', 'tests', 'trust-safety', 'package.json'))('pg');
  let lastError;
  for (let i = 1; i <= attempts; i++) {
    const client = new pg.Client({
      ...POOLER,
      user: `${ROLE}.${PROJECT_REF}`,
      password: pw,
      ssl: { rejectUnauthorized: false }, // same as the workflow's PGSSLMODE=require: encrypted, host not pinned
      connectionTimeoutMillis: 15000,
    });
    try {
      await client.connect();
      const r = await client.query(
        "SELECT current_user AS u, current_setting('default_transaction_read_only') AS ro, pg_has_role(current_user, 'pg_read_all_data', 'member') AS reads_all",
      );
      await client.end();
      return r.rows[0];
    } catch (e) {
      lastError = e;
      await client.end().catch(() => {});
      // The pooler can take a few seconds to notice a new password.
      if (i < attempts) await new Promise((res) => setTimeout(res, 5000));
    }
  }
  throw lastError;
}

function alterRole(verifier) {
  const dir = mkdtempSync(join(tmpdir(), 'h24-rotate-'));
  const file = join(dir, 'alter.sql');
  try {
    writeFileSync(file, `ALTER ROLE ${ROLE} PASSWORD '${verifier}';\n`, { mode: 0o600 });
    // One fixed command string (npx needs a shell on Windows). It contains only
    // constants and the temp-file path, never the password or the verifier.
    const r = spawnSync(`npx --no-install supabase db query --linked --yes -f "${file}"`, {
      cwd: ROOT,
      encoding: 'utf8',
      shell: true,
    });
    const out = `${r.stdout || ''}\n${r.stderr || ''}`;
    if (r.status !== 0 || /"_tag"\s*:\s*"Error"|ERROR:/.test(out)) {
      const m = out.match(/"message"\s*:\s*"([^"]{0,300})/) || out.match(/(ERROR:[^\n]{0,300})/);
      throw new Error(`Supabase refused the password change: ${m ? m[1] : out.trim().slice(-300)}`);
    }
  } finally {
    try { unlinkSync(file); } catch {}
    try { rmdirSync(dir); } catch {}
  }
}

function setGithubSecret(pw) {
  const r = spawnSync('gh', ['secret', 'set', SECRET, '--repo', REPO], { input: pw, encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`gh secret set failed: ${(r.stderr || '').trim().slice(0, 300)}`);
}

async function main() {
  const checkOnly = process.argv.includes('--check');
  const pw = await readStdin();
  validate(pw);
  console.log(`Password received from stdin (${pw.length} characters). It will not be shown.`);

  if (checkOnly) {
    const who = await tryLogin(pw, 1);
    console.log(`CHECK PASSED: this password logs in as ${who.u} (read-only: ${who.ro}, reads all data: ${who.reads_all}).`);
    return;
  }

  console.log('1/3  Setting the new password in production (only its SCRAM hash is sent)...');
  alterRole(scramVerifier(pw));
  console.log('     Done.');

  console.log('2/3  Logging in as help24_backup the way the nightly backup does...');
  const who = await tryLogin(pw);
  if (who.u !== ROLE || who.ro !== 'on' || who.reads_all !== true) {
    throw new Error(`Logged in, but the session is not what the backup expects (user ${who.u}, read-only ${who.ro}, reads all ${who.reads_all}). GitHub secret NOT updated.`);
  }
  console.log(`     Login OK: user ${who.u}, read-only ${who.ro}, reads all data ${who.reads_all}.`);

  console.log(`3/3  Updating GitHub secret ${SECRET} with the same password...`);
  setGithubSecret(pw);
  console.log('     Done.');
  console.log('\nRotation complete. Now run:  Remove-Variable pw; Set-Clipboard " "');
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((e) => {
    // Error text never contains the password: it is only ever sent to pg (which does
    // not echo it) and to gh's stdin.
    console.error(`\nSTOPPED: ${e.message}`);
    process.exit(1);
  });
}
