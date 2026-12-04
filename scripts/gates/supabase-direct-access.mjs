#!/usr/bin/env node
// Gate: nothing NEW talks to Supabase directly from the app or the browser.
//
// Rule (CLAUDE.md, "Data access"): new features go through the NestJS API.
// Existing direct calls are recorded in supabase-direct-access.baseline.json
// and may stay, shrink or move; the count per file and kind may never grow,
// and a file with no entry may not start talking to Supabase.
//
//   node scripts/gates/supabase-direct-access.mjs            check (CI)
//   node scripts/gates/supabase-direct-access.mjs --update   rewrite baseline
//
// --update is for recording a DECREASE (something moved behind NestJS), or a
// reviewed exception the owner approved in the PR. Raising the baseline
// without that approval defeats the rule.
//
// Not in scope: backend/ (it IS the NestJS API) and workers/ (server-side,
// they hold their own credentials and are reviewed separately).

import { readFileSync, readdirSync, statSync, writeFileSync, existsSync } from 'node:fs';
import { join, relative, sep, extname, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const BASELINE = join(ROOT, 'scripts', 'gates', 'supabase-direct-access.baseline.json');

const SURFACES = [
  { dir: 'mobile-app/lib', exts: ['.dart'] },
  { dir: 'admin-dashboard', exts: ['.ts', '.tsx', '.js', '.jsx', '.mjs'] },
  { dir: 'help24_website', exts: ['.ts', '.tsx', '.js', '.jsx', '.mjs'] },
];
const SKIP_DIRS = new Set(['node_modules', '.next', 'build', 'dist', 'out', '.dart_tool', 'coverage', 'e2e', 'test', 'tests', '__tests__']);
// Test doubles and specs fake Supabase on purpose; they are not access.
const SKIP_FILE = /\.(test|spec)\.[cm]?[jt]sx?$|_test\.dart$/;

// Each kind is one way of reaching Supabase without going through NestJS.
const KINDS = {
  // supabase.from('table'): a string literal, so Array.from(x) / List.from(x)
  // do not count. Excludes storage.from('bucket'), counted as `storage`.
  table: /(?<!\.storage\s*)\.from\(\s*['"`][A-Za-z_][\w.]*['"`]/g,
  rpc: /\.rpc\(\s*['"`]/g,
  storage: /\.storage\s*\.\s*from\(/g,
  realtime: /\.channel\(\s*['"`]|onPostgresChanges\(|['"`]postgres_changes['"`]/g,
  rest_url: /\/(?:rest|storage|functions|auth)\/v1\//g,
  edge_function: /\.functions\s*\.\s*invoke\(/g,
  supabase_auth: /\.auth\s*\.\s*(?:admin\b|signIn\w*|signUp|getUser|updateUser|resetPasswordForEmail|exchangeCodeForSession|setSession|getSession|verifyOtp|onAuthStateChange)/g,
};

function* walk(dir) {
  for (const name of readdirSync(dir)) {
    if (SKIP_DIRS.has(name) || name.startsWith('.git')) continue;
    const p = join(dir, name);
    const st = statSync(p);
    if (st.isDirectory()) yield* walk(p);
    else yield p;
  }
}

function scan() {
  const result = {};
  for (const { dir, exts } of SURFACES) {
    const abs = join(ROOT, dir);
    if (!existsSync(abs)) continue;
    for (const file of walk(abs)) {
      if (!exts.includes(extname(file)) || SKIP_FILE.test(file)) continue;
      const text = readFileSync(file, 'utf8');
      const counts = {};
      for (const [kind, re] of Object.entries(KINDS)) {
        const n = (text.match(re) || []).length;
        if (n) counts[kind] = n;
      }
      if (Object.keys(counts).length) result[relative(ROOT, file).split(sep).join('/')] = counts;
    }
  }
  return Object.fromEntries(Object.entries(result).sort(([a], [b]) => a.localeCompare(b)));
}

function totals(map) {
  const t = {};
  for (const counts of Object.values(map)) for (const [k, n] of Object.entries(counts)) t[k] = (t[k] || 0) + n;
  return t;
}

const current = scan();

if (process.argv.includes('--update')) {
  writeFileSync(BASELINE, JSON.stringify(current, null, 2) + '\n');
  console.log('Baseline written:', totals(current));
  process.exit(0);
}

if (!existsSync(BASELINE)) {
  console.error('No baseline. Run with --update once to record the current state.');
  process.exit(1);
}

const baseline = JSON.parse(readFileSync(BASELINE, 'utf8'));
const grew = [];
const shrank = [];
for (const [file, counts] of Object.entries(current)) {
  for (const [kind, n] of Object.entries(counts)) {
    const before = baseline[file]?.[kind] ?? 0;
    if (n > before) grew.push(`${file}: ${kind} ${before} -> ${n}`);
  }
}
for (const [file, counts] of Object.entries(baseline)) {
  for (const [kind, before] of Object.entries(counts)) {
    const n = current[file]?.[kind] ?? 0;
    if (n < before) shrank.push(`${file}: ${kind} ${before} -> ${n}`);
  }
}

if (grew.length) {
  console.error('New direct Supabase access from the app or the browser:\n');
  for (const g of grew) console.error('  ' + g);
  console.error(`
Rule (CLAUDE.md, "Data access"): new features go through the NestJS API.
Add an endpoint in backend/ and call it from the client instead.

If this is a deliberate, owner-approved exception, run
  node scripts/gates/supabase-direct-access.mjs --update
and say why in the pull request.`);
  process.exit(1);
}

if (shrank.length) {
  console.log('Direct access went DOWN (good). Record it so it cannot creep back:');
  for (const s of shrank) console.log('  ' + s);
  console.log('  node scripts/gates/supabase-direct-access.mjs --update');
}
console.log('Supabase direct-access gate passed:', totals(current));
