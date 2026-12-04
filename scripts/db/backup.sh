#!/usr/bin/env bash
# Dumps the Help24 production database into <out-dir>.
#
#   help24.dump        pg_dump custom format: schemas public, identity, auth,
#                      storage, supabase_migrations (schema + data)
#   fingerprint.tsv    per-table row count + md5, taken in the SAME snapshot
#   roles.txt          role names the dump refers to (for restoring elsewhere)
#   schema.sql         normalised schema-only dump (drift check / baseline)
#   manifest.txt       versions, timings, sizes
#
# The dump and the fingerprint share one exported snapshot, so the restore
# drill can demand an exact match even if the app writes during the backup.
#
# Connection comes from libpq env vars: PGHOST PGPORT PGUSER PGPASSWORD
# PGDATABASE PGSSLMODE (the workflow sets them; see db-backup.yml).
#
# Never prints data, counts or hashes: the repository and its Actions logs
# are public.
set -euo pipefail

OUT="${1:?usage: backup.sh <out-dir>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${PGHOST:?PGHOST not set}" "${PGUSER:?PGUSER not set}" "${PGPASSWORD:?PGPASSWORD not set}"
export PGPORT="${PGPORT:-5432}" PGDATABASE="${PGDATABASE:-postgres}" PGSSLMODE="${PGSSLMODE:-require}"

SCHEMAS=(public identity auth storage supabase_migrations)
SESSION_SETTINGS="SET TimeZone='UTC'; SET DateStyle='ISO, YMD'; SET IntervalStyle='postgres'; SET extra_float_digits=1; SET bytea_output='hex';"

mkdir -p "$OUT"
started=$(date +%s)

# The Supabase pooler is several servers behind one name, and after a password
# change some of them keep the old one for a while: the first real run saw one
# connection accepted and the next refused, seconds apart, with the same
# password. So every connection gets up to 4 attempts, 20 s apart. A password
# that is really wrong still fails, about a minute later.
retry() {
  local attempt
  for attempt in 1 2 3 4; do
    "$@" && return 0
    if [[ $attempt -lt 4 ]]; then
      echo "Connection attempt $attempt failed; retrying in 20 s." >&2
      sleep 20
    fi
  done
  return 1
}

# 1. Hold a read-only REPEATABLE READ transaction open and export its snapshot.
# stdbuf: psql's stdout is a pipe here, so without line buffering the snapshot
# id could sit in a buffer while we wait for it.
open_snapshot() {
  coproc SNAP { stdbuf -oL -eL psql -X -q -A -t -v ON_ERROR_STOP=1 2>&1; }
  printf '%s\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT pg_export_snapshot();\n' \
    "$SESSION_SETTINGS" >&"${SNAP[1]}"
  IFS= read -r -t 120 snapshot <&"${SNAP[0]}" || snapshot=""
  [[ "$snapshot" =~ ^[0-9A-Fa-f]+-[0-9A-Fa-f]+-[0-9]+$ ]] && return 0
  echo "Snapshot session failed: ${snapshot%%DETAIL*}" >&2
  wait "$SNAP_PID" 2>/dev/null || true
  return 1
}
retry open_snapshot || { echo "::error::could not open the snapshot session"; exit 1; }

# 2. Dump schema + data inside that snapshot.
schema_args=()
for s in "${SCHEMAS[@]}"; do schema_args+=(--schema="$s"); done
retry pg_dump --format=custom --compress=9 --snapshot="$snapshot" \
  "${schema_args[@]}" --file="$OUT/help24.dump"

# 3. Fingerprint every table inside the same snapshot.
{ cat "$HERE/fingerprint.sql"; printf '\\echo __END__\n'; } >&"${SNAP[1]}"
: > "$OUT/fingerprint.tsv"
while IFS= read -r -t 600 line <&"${SNAP[0]}"; do
  [[ "$line" == "__END__" ]] && break
  if [[ "$line" == *ERROR* || "$line" == psql:* ]]; then
    echo "::error::fingerprint query failed: ${line%%DETAIL*}"
    exit 1
  fi
  [[ -n "$line" ]] && printf '%s\n' "$line" >> "$OUT/fingerprint.tsv"
done
printf 'COMMIT;\n\\q\n' >&"${SNAP[1]}"
wait "$SNAP_PID" 2>/dev/null || true

tables=$(wc -l < "$OUT/fingerprint.tsv" | tr -d ' ')
if [[ "$tables" -lt 50 ]]; then
  echo "::error::fingerprint covered only $tables tables; expected 70+"
  exit 1
fi

# 4. Role names (no passwords, no attributes beyond the name).
retry psql -X -A -t -v ON_ERROR_STOP=1 \
  -c "SELECT rolname FROM pg_roles WHERE rolname !~ '^pg_' ORDER BY 1" > "$OUT/roles.txt"

# 4b. Extensions and the schema each lives in. A schema-limited dump does not
# include them, so the restore creates the ones stock PostgreSQL has first.
retry psql -X -A -t -F ' ' -v ON_ERROR_STOP=1 \
  -c "SELECT e.extname, n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname <> 'plpgsql' ORDER BY 1" \
  > "$OUT/extensions.txt"

# 5. Normalised schema dump for the drift check.
retry bash "$HERE/schema-dump.sh" "$OUT/schema.sql"

finished=$(date +%s)
{
  echo "created_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "server_version=$(psql -X -A -t -c 'SHOW server_version')"
  echo "pg_dump_version=$(pg_dump --version)"
  echo "snapshot=$snapshot"
  echo "schemas=${SCHEMAS[*]}"
  echo "tables_fingerprinted=$tables"
  echo "dump_bytes=$(stat -c %s "$OUT/help24.dump")"
  echo "dump_seconds=$((finished - started))"
  echo "git_sha=${GITHUB_SHA:-local}"
} > "$OUT/manifest.txt"

echo "Backup written: $tables tables fingerprinted, $(( $(stat -c %s "$OUT/help24.dump") / 1024 )) KiB dump, $((finished - started)) s."
