-- 151: at most one OPEN payment (pending or paid) per post.
--
-- WHY (owner report 2026-12-14): on a slow network a button tapped several
-- times fires several requests once the network returns. initiatePayment
-- checks "is there already a pending/paid transaction for this post?" and
-- then inserts, so two requests arriving together could both pass the check
-- and send two M-Pesa prompts for one job. The app now sends each action once,
-- and this makes the database refuse the second one regardless of the client.
--
-- The rule is exactly the one mpesa.service.ts already checks in code
-- (status IN ('pending','paid')). The backend maps a unique violation (23505)
-- on insert to the same 409 "A payment is already in progress for this
-- service." Failed/refunded/released rows are untouched, so a failed attempt
-- can still be retried.
--
-- Checked before applying: no post has more than one pending/paid row
-- (read-only query on production, 2026-12-14: 0 rows).
--
-- APPLIED to production 2026-12-14 (owner-approved) via
-- `supabase db query --remote --yes --file`; index verified in pg_indexes;
-- baseline.sql refreshed from the backup job's live-schema artifact
-- (run 49262432350, the only drift was this index).

create unique index if not exists transactions_one_open_per_post
  on public.transactions (post_id)
  where status in ('pending', 'paid');
