-- 148: post-images accepts uploads from signed-in members only.
--
-- WHY
--   Two permissive INSERT policies on storage.objects let the `public` role
--   (which includes `anon`) upload into the PUBLIC post-images bucket:
--     "Anyone can upload to post-images"   WITH CHECK (bucket_id = 'post-images')
--     "Allow uploads 1hys5dx_0"            WITH CHECK (bucket_id = 'post-images')
--   The publishable key ships inside the APK, so anyone could host files
--   (up to 5 MB, image MIME types) on Help24's storage under a public URL.
--   Found in docs/architecture/supabase-independence-assessment.md, §4.2.
--
-- WHY NOTHING BREAKS (read-only evidence from production, 2026-12-04)
--   * Every app upload since 2026-07-27 carries a member JWT: 36/36 objects
--     under posts/ have an owner_id. The only ownerless uploads since July are
--     49 thumbnails written in one 70-second burst on 2026-11-08, i.e. a
--     service_role backfill. service_role bypasses RLS and is unaffected.
--   * The app uploads post photos only AFTER the posts INSERT succeeds
--     (post_service.dart createPost/createJob), and that INSERT already
--     requires `authenticated` (policy posts_insert_own). If the photo upload
--     could run, the session already exists.
--   * The other path, StorageService.uploadProfileImage (post-images/avatars/
--     <uid>.<ext>), has produced 0 objects ever. If it ever runs without a
--     session, the profile write right after it (users_insert_own,
--     authenticated) would fail anyway.
--   * The backend never uploads to this bucket (it only deletes, with
--     service_role). The website and the dashboard do not upload at all.
--   * SELECT (public read) is unchanged, so every existing photo URL and the
--     img.help24.co.ke Worker keep working.
--
-- WHAT CHANGES
--   INSERT into post-images requires role `authenticated` and one of the two
--   paths the app writes:
--     posts/<file>                 photos and thumbnails (names are UUIDs)
--     avatars/<own uid>.<ext>      a member's own avatar only
--   The RESTRICTIVE chat_attachments policies from 119 stay as they are.
--
-- APPLY: one transaction. ROLLBACK SQL at the bottom restores the exact
-- previous policies.

BEGIN;

DROP POLICY IF EXISTS "Anyone can upload to post-images" ON storage.objects;
DROP POLICY IF EXISTS "Allow uploads 1hys5dx_0" ON storage.objects;

CREATE POLICY post_images_insert_signed_in
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'post-images'
    AND (
      -- posts/<file>, one segment, no sub-folders
      name ~ '^posts/[^/]+$'
      OR (
        -- avatars/<uid>.<ext>, where <uid> is the caller's own Firebase UID
        name ~ '^avatars/[^/]+\.[A-Za-z0-9]+$'
        AND regexp_replace(substr(name, 9), '\.[A-Za-z0-9]+$', '')
            = (SELECT auth.jwt() ->> 'user_id')
      )
    )
  );

COMMIT;

-- VERIFY (read-only):
--   SELECT policyname, cmd, roles, with_check FROM pg_policies
--   WHERE schemaname = 'storage' AND policyname ILIKE '%post%images%';
--   Expect: post_images_insert_signed_in (INSERT, {authenticated}), the two
--   RESTRICTIVE chat-attachment policies, "Anyone can view post-images".
--   No INSERT policy for {public} on post-images.
--
-- ROLLBACK (restores the pre-148 state exactly):
--   BEGIN;
--   DROP POLICY IF EXISTS post_images_insert_signed_in ON storage.objects;
--   CREATE POLICY "Anyone can upload to post-images" ON storage.objects
--     FOR INSERT TO public WITH CHECK (bucket_id = 'post-images');
--   CREATE POLICY "Allow uploads 1hys5dx_0" ON storage.objects
--     FOR INSERT TO public WITH CHECK (bucket_id = 'post-images');
--   COMMIT;
