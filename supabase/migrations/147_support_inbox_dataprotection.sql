-- =============================================================================
-- Migration 147: dataprotection@ gets its own place in the Inbox
-- =============================================================================
-- Widens one CHECK: a support conversation's label may now be 'dataprotection'
-- as well as 'support', 'general' and 'security'. No rows change; nothing else
-- is touched.
--
-- Mail to dataprotection@help24.co.ke (Kenya Data Protection Act requests:
-- access, correction, deletion) is filed as 'dataprotection', listed only on
-- its own in the dashboard, never mixed with support@ and info@, and answered
-- from dataprotection@ as "Help24 Data Protection" (backend support-rules.ts
-- identityFor). When security@ is also addressed, Security wins.
--
-- Apply BEFORE the backend that files dataprotection@ mail, so no insert is
-- refused.
--
-- Rollback (only while no 'dataprotection' rows exist):
--   ALTER TABLE public.support_conversations DROP CONSTRAINT support_conversations_label_check;
--   ALTER TABLE public.support_conversations ADD CONSTRAINT support_conversations_label_check
--     CHECK (label IN ('support', 'general', 'security'));
-- =============================================================================

ALTER TABLE public.support_conversations DROP CONSTRAINT IF EXISTS support_conversations_label_check;
ALTER TABLE public.support_conversations ADD CONSTRAINT support_conversations_label_check
  CHECK (label IN ('support', 'general', 'security', 'dataprotection'));
