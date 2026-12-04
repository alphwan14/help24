// Layout rules a phone depends on, checked across every page and component.
// The visual audit (npm run audit:mobile) finds these on the pages it can
// reach; this gate keeps them out of the ones it cannot (detail pages).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

function tsxFiles(dir) {
  const out = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) out.push(...tsxFiles(p));
    else if (e.name.endsWith(".tsx")) out.push(p);
  }
  return out;
}
const FILES = [...tsxFiles(join(ROOT, "app")), ...tsxFiles(join(ROOT, "components"))];
const classNames = (src) => [...src.matchAll(/className="([^"]*)"/g)].map((m) => m[1].split(/\s+/));

test("every grid with breakpoint columns names its phone column too", () => {
  // `grid lg:grid-cols-2` on a phone is ONE AUTO-SIZED column, as wide as the
  // longest unbreakable line inside it: a truncated title in Operations > Live
  // made the page 683 px wide on a 360 px phone. `grid-cols-1` is
  // minmax(0, 1fr), which lets the content shrink and truncate as intended.
  const bad = [];
  for (const f of FILES) {
    for (const toks of classNames(readFileSync(f, "utf8"))) {
      if (toks.includes("grid") && toks.some((t) => /^(sm|md|lg|xl|2xl):grid-cols-/.test(t)) && !toks.some((t) => t.startsWith("grid-cols-"))) {
        bad.push(`${relative(ROOT, f)}: ${toks.join(" ")}`);
      }
    }
  }
  assert.deepEqual(bad, [], `add grid-cols-1:\n${bad.join("\n")}`);
});

test("a filled selection uses the theme's action roles, not gray-900 with white", () => {
  // gray-900 turns light in dark mode while white stays white: the security
  // log's chosen "Everyone" tab became white on near-white. bg-action with
  // text-on-action flip together.
  const bad = [];
  for (const f of FILES) {
    const src = readFileSync(f, "utf8");
    // One quoted class string, on one line (not prose that names the classes).
    for (const m of src.matchAll(/["'`]([^"'`\r\n]*\bbg-gray-900\b[^"'`\r\n]*)["'`]/g)) {
      if (/\btext-white\b/.test(m[1])) bad.push(`${relative(ROOT, f)}: ${m[1]}`);
    }
  }
  assert.deepEqual(bad, [], `use bg-action text-on-action:\n${bad.join("\n")}`);
});
