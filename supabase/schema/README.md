# Live schema baseline

**`baseline.sql` is what production is.** The folder `../migrations/` is the history of how it got there. That history cannot be replayed: `006` deletes all marketplace data, and `011` breaks signup.

## What is in it

- **Every schema Help24 owns** (`public`, `identity`): tables, constraints, indexes, functions, triggers, views, RLS policies and grants. This is produced by the same `pg_dump` pipeline `supabase db dump` uses.
- **What Help24 configures inside Supabase-owned schemas:** storage bucket settings, storage policies, and the tables published to Realtime.
- **No data.**

## How it is produced

`scripts/db/schema-dump.sh` generates it. The nightly backup (`.github/workflows/db-backup.yml`) runs that script against production and compares the result with this file:

| Result | What the job does |
|---|---|
| Same | Nothing. |
| Different (drift) | The job fails **after** the backup has been stored. It shows the changed lines and attaches the full live schema as the artifact `live-schema`. |
| `baseline.sql` missing | A warning only. The artifact is attached so the first baseline can be committed. |

## After applying a migration to production

Either of these works:

1. **Use the nightly run.** Wait for the next run, or start one by hand (Actions → Database backup → Run workflow). Download the `live-schema` artifact and commit it as `baseline.sql` in the same PR as the migration.
2. **Generate it yourself** with `scripts/db/schema-dump.sh supabase/schema/baseline.sql`. This needs `pg_dump` 17 and the `help24_backup` credentials in `PG*` environment variables.

## Rebuilding the database from scratch

`baseline.sql` restores the structure. For structure **and** data, restore a nightly backup instead (`docs/runbooks/database-backup-and-restore.md`); the backup carries its own copy of the schema.
