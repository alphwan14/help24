-- =============================================================================
-- Migration 149: a customer's private label for a provider
-- =============================================================================
-- Owner decision 2026-12-05 (My providers): a customer can give a provider a
-- label of their own, the way a fundi's number is saved in a phone ("Kamau,
-- fundi wa maji, Kilimani"). One label per customer per provider.
--
-- PRIVATE AND BESIDE, NEVER INSTEAD:
--   - Only the customer who wrote it ever sees it. The provider does not, and it
--     appears on no receipt, chat, dispute or admin view as the provider's name.
--   - The app shows it next to the provider's real name, never in place of it,
--     so in a dispute or a report everyone is talking about the same person.
--
-- ACCESS: backend only (NestJS-first rule, CLAUDE.md). RLS is on with no policy
-- for anon or authenticated, and only service_role is granted. The app reads
-- and writes labels through GET /jobs/my-providers and PUT /jobs/provider-label.
--
-- Additive: a new table, nothing existing changes. Apply BEFORE the backend
-- that reads it (the backend also tolerates its absence: no labels shown).
--
-- Rollback: DROP TABLE public.provider_labels;
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.provider_labels (
  user_id     text        NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  provider_id text        NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  label       text        NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, provider_id),
  CONSTRAINT provider_labels_not_self CHECK (user_id <> provider_id),
  CONSTRAINT provider_labels_label_length CHECK (char_length(btrim(label)) BETWEEN 1 AND 60)
);

COMMENT ON TABLE public.provider_labels IS
  'A customer''s private label for a provider (My providers). Seen only by user_id; shown beside the provider''s real name, never instead of it. Backend-only (service_role).';

ALTER TABLE public.provider_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.provider_labels FROM anon, authenticated;
GRANT ALL ON TABLE public.provider_labels TO service_role;
