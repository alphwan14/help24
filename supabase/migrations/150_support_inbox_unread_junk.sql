-- =============================================================================
-- Migration 150: the Inbox knows what is unread, and spam has a Junk folder
-- =============================================================================
-- Owner decision 2026-12-07 (dashboard Inbox redesign): "unread" is shared by
-- the team (a conversation is read once any admin opens it; "Mark as unread"
-- brings it back for everyone), and spam goes to Junk instead of being
-- deleted. Nothing is ever deleted here.
--
-- support_conversations gains:
--   last_member_message_at  when the member last wrote (mail or app; notes and
--                           staff replies do not count). Kept by a trigger on
--                           support_messages, so every insert path agrees.
--   staff_read_at           when an admin last opened the conversation, or
--                           NULL after "Mark as unread".
--   unread                  generated: never opened (staff_read_at NULL: new mail,
--                           or "Mark as unread"), or the member wrote after the
--                           last read. A column, so the dashboard counts it with
--                           one query. A conversation an admin starts is created
--                           read (the backend sets staff_read_at).
--   junk_at / junk_by       set by "Move to junk", cleared by "Not junk". A
--                           junk conversation is out of every list and count
--                           except the Junk folder. Its status is untouched,
--                           so restoring it puts it back where it was.
--
-- Existing conversations are backfilled as READ (staff_read_at = now()), so
-- the first day does not open with every old thread marked unread.
--
-- Apply BEFORE the backend that reads these columns.
--
-- Rollback:
--   DROP TRIGGER IF EXISTS trg_support_member_message_at ON public.support_messages;
--   DROP FUNCTION IF EXISTS public.fn_support_member_message_at();
--   ALTER TABLE public.support_conversations
--     DROP COLUMN IF EXISTS unread, DROP COLUMN IF EXISTS junk_by,
--     DROP COLUMN IF EXISTS junk_at, DROP COLUMN IF EXISTS staff_read_at,
--     DROP COLUMN IF EXISTS last_member_message_at;
-- =============================================================================

ALTER TABLE public.support_conversations
  ADD COLUMN IF NOT EXISTS last_member_message_at timestamptz,
  ADD COLUMN IF NOT EXISTS staff_read_at          timestamptz,
  ADD COLUMN IF NOT EXISTS junk_at                timestamptz,
  ADD COLUMN IF NOT EXISTS junk_by                uuid REFERENCES public.admin_users (id) ON DELETE SET NULL;

-- When each member last wrote, from the messages already stored.
UPDATE public.support_conversations c
   SET last_member_message_at = m.last_at
  FROM (
    SELECT conversation_id, max(created_at) AS last_at
      FROM public.support_messages
     WHERE author = 'member' AND internal = false
     GROUP BY conversation_id
  ) m
 WHERE m.conversation_id = c.id;

-- Everything that exists today counts as read.
UPDATE public.support_conversations SET staff_read_at = now() WHERE staff_read_at IS NULL;

ALTER TABLE public.support_conversations
  ADD COLUMN IF NOT EXISTS unread boolean GENERATED ALWAYS AS (
    staff_read_at IS NULL
    OR (last_member_message_at IS NOT NULL AND last_member_message_at > staff_read_at)
  ) STORED;

CREATE INDEX IF NOT EXISTS support_conversations_unread_idx
  ON public.support_conversations (label) WHERE unread AND junk_at IS NULL;
CREATE INDEX IF NOT EXISTS support_conversations_junk_idx
  ON public.support_conversations (junk_at) WHERE junk_at IS NOT NULL;

-- A member message moves the conversation's member clock forward, whichever
-- path stored it (inbound mail, the app, a retry).
CREATE OR REPLACE FUNCTION public.fn_support_member_message_at()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.author = 'member' AND NEW.internal = false THEN
    UPDATE public.support_conversations
       SET last_member_message_at = GREATEST(COALESCE(last_member_message_at, NEW.created_at), NEW.created_at)
     WHERE id = NEW.conversation_id;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_support_member_message_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_support_member_message_at ON public.support_messages;
CREATE TRIGGER trg_support_member_message_at
  AFTER INSERT ON public.support_messages
  FOR EACH ROW EXECUTE FUNCTION public.fn_support_member_message_at();
