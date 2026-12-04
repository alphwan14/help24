#!/usr/bin/env bash
# Restores a backup directory (written by backup.sh) into an ORDINARY
# PostgreSQL 17 server and proves it is complete: every table's row count and
# content hash must equal the fingerprint taken from production in the same
# snapshot as the dump.
#
#   DRILL_URL=postgres://postgres:<pw>@localhost:5432/postgres \
#     scripts/db/restore-drill.sh <backup-dir>
#
# DRILL_URL must point at a throwaway server where we may create roles and a
# database called help24_drill (dropped and recreated each run). NEVER point it
# at production.
#
# What "ordinary" means: stock postgres:17. The only Supabase things we add
# are what a dump of a Supabase database refers to but does not contain:
#   * the role names (as NOLOGIN placeholders, so ownership and GRANTs restore),
#   * the `extensions` schema holding uuid-ossp and pgcrypto.
# auth.jwt(), the storage functions and so on come back from the dump itself.
#
# Prints no data, counts or hashes (public CI logs); on a mismatch it names
# the tables only.
set -euo pipefail

DIR="${1:?usage: restore-drill.sh <backup-dir>}"
: "${DRILL_URL:?DRILL_URL not set (a throwaway PostgreSQL 17, never production)}"
HERE="$(cd "$(dirname "$0")" && pwd)"

# Make sure nothing below can reach production through inherited env vars.
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSSLMODE PGSERVICE

case "$DRILL_URL" in
  *supabase.co*|*supabase.com*) echo "::error::DRILL_URL points at Supabase. Refusing."; exit 1 ;;
esac

for f in help24.dump fingerprint.tsv roles.txt; do
  [[ -s "$DIR/$f" ]] || { echo "::error::$DIR/$f missing or empty"; exit 1; }
done

DB=help24_drill
DRILL_DB_URL="${DRILL_URL%/*}/$DB"
SESSION_SETTINGS="SET TimeZone='UTC'; SET DateStyle='ISO, YMD'; SET IntervalStyle='postgres'; SET extra_float_digits=1; SET bytea_output='hex';"

started=$(date +%s)

psql "$DRILL_URL" -X -q -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" \
  -c "CREATE DATABASE $DB TEMPLATE template0 ENCODING 'UTF8'"

# Roles: create every name the source cluster had, as NOLOGIN placeholders.
psql "$DRILL_URL" -X -q -v ON_ERROR_STOP=1 -v names="$(cat "$DIR/roles.txt")" <<'SQL'
SELECT format('CREATE ROLE %I NOLOGIN', r)
FROM unnest(string_to_array(:'names', E'\n')) AS r
WHERE r <> '' AND NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
\gexec
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    ALTER ROLE service_role BYPASSRLS;
  END IF;
END $$;
SQL

# Extensions, in the schema production keeps each one in. A schema-limited
# dump does not contain them. Production's list comes from extensions.txt;
# platform-only ones (supabase_vault, pg_net, ...) do not exist in stock
# PostgreSQL and are skipped by name. Help24's schemas do not use them.
if [[ -s "$DIR/extensions.txt" ]]; then
  exts="$(cat "$DIR/extensions.txt")"
else
  # Backups written before extensions.txt existed.
  exts=$'uuid-ossp extensions\npgcrypto extensions\npg_trgm public'
fi
psql "$DRILL_DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 -v exts="$exts" <<'SQL'
SELECT stmt
FROM (SELECT split_part(l, ' ', 1) AS ext, split_part(l, ' ', 2) AS sch
      FROM unnest(string_to_array(:'exts', E'\n')) AS l WHERE l <> '') e
JOIN pg_available_extensions a ON a.name = e.ext
CROSS JOIN LATERAL (VALUES
  (1, format('CREATE SCHEMA IF NOT EXISTS %I', e.sch)),
  (2, format('CREATE EXTENSION IF NOT EXISTS %I WITH SCHEMA %I', e.ext, e.sch))) AS v(o, stmt)
ORDER BY e.ext, v.o
\gexec
SELECT 'Platform-only extensions skipped: ' || string_agg(e.ext, ', ' ORDER BY e.ext)
FROM (SELECT split_part(l, ' ', 1) AS ext
      FROM unnest(string_to_array(:'exts', E'\n')) AS l WHERE l <> '') e
WHERE NOT EXISTS (SELECT 1 FROM pg_available_extensions a WHERE a.name = e.ext)
HAVING count(*) > 0;
SQL

# Restore. Any error fails the drill: a backup that restores "mostly" is not
# a backup.
set +e
# Every entry except "CREATE SCHEMA public": a new database already has it.
pg_restore --list "$DIR/help24.dump" \
  | grep -v -E '^[0-9]+; [0-9]+ [0-9]+ SCHEMA - public ' > "$DIR/restore.list"
pg_restore --dbname="$DRILL_DB_URL" --no-password --use-list="$DIR/restore.list" \
  "$DIR/help24.dump" 2> "$DIR/restore.log"
rc=$?
set -e
if [[ $rc -ne 0 ]]; then
  echo "::error::pg_restore reported errors ($(grep -c 'error:' "$DIR/restore.log" || true)). First ones:"
  # Error text names objects, never row data, so it is safe to print.
  grep -m 15 -A1 'error:' "$DIR/restore.log" || true
  exit 1
fi
restored=$(date +%s)

# Fingerprint the copy exactly as production was fingerprinted.
{ echo "$SESSION_SETTINGS"; cat "$HERE/fingerprint.sql"; } \
  | psql "$DRILL_DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 \
  | sed '/^$/d' > "$DIR/fingerprint.restored.tsv"

if ! diff -q <(sort "$DIR/fingerprint.tsv") <(sort "$DIR/fingerprint.restored.tsv") > /dev/null; then
  echo "::error::Restored copy differs from production. Tables affected:"
  diff <(sort "$DIR/fingerprint.tsv") <(sort "$DIR/fingerprint.restored.tsv") \
    | grep -E '^[<>]' | cut -f1 | sed -E 's/^[<>] //' | sort -u | sed 's/^/  /'
  exit 1
fi

tables=$(wc -l < "$DIR/fingerprint.tsv" | tr -d ' ')
echo "Restore drill passed: $tables tables restored into PostgreSQL $(psql "$DRILL_URL" -X -A -t -c 'SHOW server_version' | cut -d' ' -f1), every row identical. Restore took $((restored - started)) s."
echo "restore_seconds=$((restored - started))" >> "$DIR/manifest.txt"
echo "drill_tables_verified=$tables" >> "$DIR/manifest.txt"
