-- One line per table: <schema.table> TAB <row count> TAB <md5 of every row>.
--
-- Run in the live database (inside the backup's snapshot) and again in the
-- restored copy. Identical output means every row came back byte for byte.
--
-- Determinism: rows are compared as their text form, sorted with the "C"
-- collation (byte order, identical on every server), and the caller pins
-- TimeZone, DateStyle, IntervalStyle, extra_float_digits and bytea_output
-- before running this (see backup.sh SESSION_SETTINGS).
--
-- Cost: sorts each table in memory. Fine for years at Help24's size (the
-- largest table is ~6k rows); revisit when the database passes ~1 GB.
SELECT format('%s.%s', n.nspname, c.relname)
       || E'\t' || (xpath('/row/c/text()', x))[1]::text
       || E'\t' || (xpath('/row/h/text()', x))[1]::text
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN LATERAL query_to_xml(
  format(
    'SELECT count(*) AS c, md5(coalesce(string_agg(t::text, E''\n'' ORDER BY t::text COLLATE "C"), '''')) AS h FROM %I.%I t',
    n.nspname, c.relname),
  false, true, '') AS x
WHERE c.relkind = 'r'
  AND n.nspname = ANY (ARRAY['public', 'identity', 'auth', 'storage', 'supabase_migrations'])
ORDER BY 1;
