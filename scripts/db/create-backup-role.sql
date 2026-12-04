-- Creates the login the nightly backup uses. Run ONCE in the Supabase SQL
-- editor (Dashboard > SQL Editor > New query), after replacing the password.
--
-- What this role can do:
--   * read every table in every schema (pg_read_all_data), including rows that
--     RLS would hide (BYPASSRLS), because a backup that silently skips rows is
--     not a backup;
--   * nothing else: no INSERT/UPDATE/DELETE, no DDL, no role changes, and every
--     transaction it opens is read-only by default.
--
-- If its password ever leaks, the damage is "someone can read the database",
-- not "someone can change it". Rotate with:
--   ALTER ROLE help24_backup PASSWORD '<new password>';
--
-- Remove entirely with:
--   DROP ROLE help24_backup;
--
-- PASSWORD: use a long random one (a password manager can generate 40+
-- characters). Avoid the characters  @  :  /  ?  #  %  so it never needs
-- URL-escaping. You will paste the same password into the GitHub secret
-- SUPABASE_BACKUP_PASSWORD; nobody else needs to see it.

CREATE ROLE help24_backup
  WITH LOGIN
       BYPASSRLS
       NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
       CONNECTION LIMIT 3
       PASSWORD 'REPLACE_WITH_A_LONG_RANDOM_PASSWORD';

GRANT pg_read_all_data TO help24_backup;

ALTER ROLE help24_backup SET default_transaction_read_only = on;
ALTER ROLE help24_backup SET statement_timeout = '15min';

-- Check (should return one row: help24_backup | t | t):
SELECT r.rolname,
       r.rolbypassrls,
       pg_has_role(r.rolname, 'pg_read_all_data', 'member') AS reads_all
FROM pg_roles r
WHERE r.rolname = 'help24_backup';
