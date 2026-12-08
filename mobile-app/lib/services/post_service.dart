import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/post_model.dart';
import '../utils/feed_scope.dart';
import 'remote_config_service.dart';
import 'reputation_service.dart';
import 'storage_service.dart';
import 'supabase_auth_bridge.dart';

/// Filter options for fetching posts
class PostFilters {
  final String? searchQuery;
  final List<String>? categories;
  final String? city;
  final String? area;

  /// `posts.type` values to admit; null means every type.
  ///
  /// Was a single `String? type`, which could not express what the ranking
  /// engine expresses. Discover's "All" scope is `['request', 'offer']` — two
  /// types, not one and not all — so the old field forced the fallback to send
  /// `null` (no filter), which is how job posts appeared in Discover whenever
  /// ranking was unavailable. Supply these from [FeedScope.postTypes] rather
  /// than by hand.
  final List<String>? types;

  /// `posts.status` values to admit; null means every status.
  ///
  /// Browsing surfaces pass [kBrowsableStatuses]; Saved and My Posts pass null,
  /// because a shortlist and a management screen must keep showing listings
  /// through their whole lifecycle.
  final List<String>? statuses;

  final String? urgency;
  final double? minPrice;
  final double? maxPrice;
  final String? difficulty;
  final int limit;
  final int offset;

  const PostFilters({
    this.searchQuery,
    this.categories,
    this.city,
    this.area,
    this.types,
    this.statuses,
    this.urgency,
    this.minPrice,
    this.maxPrice,
    this.difficulty,
    this.limit = 50,
    this.offset = 0,
  });

  /// This filter set restricted to [scope], with the browsing status rule
  /// applied — the ONE place a client-side query is aligned with the engine.
  PostFilters forScope(FeedScope scope) => PostFilters(
        searchQuery: searchQuery,
        categories: categories,
        city: city,
        area: area,
        types: scope.postTypes,
        statuses: kBrowsableStatuses,
        urgency: urgency,
        minPrice: minPrice,
        maxPrice: maxPrice,
        difficulty: difficulty,
        limit: limit,
        offset: offset,
      );
}

/// A position in the chronological feed — `(created_at, id)`, the keyset
/// [PostService.probeFeedKeys] orders by.
@immutable
class FeedKey {
  final String id;

  /// The server's string, verbatim. See [PostService.probeFeedKeys].
  final String createdAt;

  const FeedKey({required this.id, required this.createdAt});

  @override
  bool operator ==(Object other) =>
      other is FeedKey && other.id == id && other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(id, createdAt);
}

/// Exception for post service errors
class PostServiceException implements Exception {
  final String message;
  final bool isNetworkError;
  
  PostServiceException(this.message, {this.isNetworkError = false});
  
  @override
  String toString() => message;
}

/// Service for handling post-related operations with Supabase
class PostService {
  static get _client => Supabase.instance.client;

  /// THE feed row shape. One definition, used by every read AND by the two
  /// writes that return a post.
  ///
  /// WHY THIS IS A CONSTANT
  /// ----------------------
  /// This string was previously copy-pasted at five read sites, and the two
  /// CREATE paths used a bare `.select()` instead — no author join. That is the
  /// whole reason a freshly posted card rendered `?` for a name, no avatar, no
  /// reputation and an "Offer Service" button on the poster's own post: the
  /// object handed back to the UI was the client's own draft with an id stapled
  /// to it, and a draft has no author. Making the shape a constant is what makes
  /// "a created post is indistinguishable from a fetched one" a property of the
  /// code rather than a thing someone has to remember.
  ///
  /// Byte-identical to `FEED_ROW_SELECT` in backend/src/feed/feed.repository.ts,
  /// so a ranked row, a fallback row and a just-created row all parse through
  /// the same `PostModel.fromJson` into the same object.
  ///
  /// People come from `public_profiles`, never `users` (migration 123). The
  /// feed used to embed every author's email and phone number into every card
  /// it served — to guests too — when all it needed was a name and whether the
  /// author has an M-Pesa number. The alias keeps the JSON key `users`, so
  /// [PostModel.fromJson] reads the same shape; `has_phone` replaces the raw
  /// number. Changing this means changing FEED_ROW_SELECT in the same commit.
  static const String feedRowSelect =
      '*, users:public_profiles!author_user_id(name, profile_image, avatar_url, has_phone, id_verified, care_status), '
      'post_images(image_url), '
      'applications(*, users:public_profiles!applicant_user_id(name, profile_image, avatar_url, profession))';

  /// Batch-warm the reputation cache for every distinct author in [authorIds],
  /// so cards paint their trust line together with the rest of the card instead
  /// of popping it in after a per-provider round-trip.
  ///
  /// Delegates to [ReputationService.warmAll] — ONE batching implementation for
  /// the feed and for the applicant lists. This used to be its own direct read
  /// of the public_provider_reputation view, which meant the feed had a batch
  /// path and every other list surface did not; the surfaces that most needed
  /// batching (an applicant list is N strangers being compared at once) were
  /// exactly the ones without it.
  static Future<void> _warmReputations(Iterable<String> authorIds) =>
      ReputationService.warmAll(authorIds);

  /// Check if error is a network error
  static bool _isNetworkError(dynamic error) {
    final errorStr = error.toString().toLowerCase();
    return errorStr.contains('socketexception') ||
           errorStr.contains('host lookup') ||
           errorStr.contains('network') ||
           errorStr.contains('connection') ||
           errorStr.contains('timeout') ||
           error is SocketException;
  }

  /// Apply [filters] to a `posts` query — every rule a browsing read shares.
  ///
  /// One definition for [fetchPosts] and [fetchTailPage], because the two must
  /// never disagree about what belongs in a feed: the tail continues a page this
  /// one (or the engine) started, and a filter applied to one but not the other
  /// would show rows below the fold that the head of the same feed excluded.
  static dynamic _applyFilters(dynamic query, PostFilters? filters) {
    if (filters == null) return query;
    // Type filter — a LIST, so this path can express exactly what
    // fn_feed_candidates expresses (see FeedScope). A single type could
    // not describe Discover's "requests and offers, but not jobs".
    if (filters.types != null && filters.types!.isNotEmpty) {
      query = query.inFilter('type', filters.types!);
    }

    // Lifecycle filter. fn_feed_candidates has always restricted the ranked
    // feed to `status = 'open'`; this path never did, so the SAME tab showed
    // assigned, completed and disputed listings whenever ranking was down.
    if (filters.statuses != null && filters.statuses!.isNotEmpty) {
      query = query.inFilter('status', filters.statuses!);
    }

    // Category filter
    if (filters.categories != null && filters.categories!.isNotEmpty) {
      query = query.inFilter('category', filters.categories!);
    }

    // Location filter (city)
    if (filters.city != null && filters.city!.isNotEmpty) {
      query = query.ilike('location', '%${filters.city}%');
    }

    // Location filter (area)
    if (filters.area != null && filters.area!.isNotEmpty) {
      query = query.ilike('location', '%${filters.area}%');
    }

    // Urgency filter
    if (filters.urgency != null && filters.urgency!.isNotEmpty) {
      query = query.eq('urgency', filters.urgency!);
    }

    // Difficulty filter
    if (filters.difficulty != null && filters.difficulty!.isNotEmpty) {
      query = query.eq('difficulty', filters.difficulty!);
    }

    // Price range filter
    if (filters.minPrice != null) {
      query = query.gte('price', filters.minPrice!);
    }
    if (filters.maxPrice != null) {
      query = query.lte('price', filters.maxPrice!);
    }

    // Search query (title, description, or category — the category match is
    // what makes CUSTOM services like "TV Repair Technician" discoverable
    // by search; the client-side instant filter already matched category
    // names, so this only aligns the server result set with it)
    if (filters.searchQuery != null && filters.searchQuery!.isNotEmpty) {
      query = query.or(
        'title.ilike.%${filters.searchQuery}%,description.ilike.%${filters.searchQuery}%,category.ilike.%${filters.searchQuery}%',
      );
    }
    return query;
  }

  /// Fetch posts with optional filters
  /// Returns list of PostModel with images and applications
  static Future<List<PostModel>> fetchPosts({PostFilters? filters}) async {
    try {
      var query = _client
          .from('posts')
          .select(feedRowSelect)
          .filter('archived_at', 'is', null); // hide archived (soft-deleted) posts

      query = _applyFilters(query, filters);

      // Order by created_at descending and apply pagination
      final response = await query
          .order('created_at', ascending: false)
          .range(
            filters?.offset ?? 0,
            (filters?.offset ?? 0) + (filters?.limit ?? 50) - 1,
          );

      // One line per load, not one per post: release builds print debugPrint
      // too, and the per-post line serialised every post's image list.
      final posts = (response as List).map((json) => PostModel.fromJson(json)).toList();
      debugPrint('[FEED] fallback loaded ${posts.length} posts');

      // Complete cards on first paint: warm author reputations BEFORE the feed
      // is handed to the UI (bounded to 2s; failure changes nothing).
      await _warmReputations(posts.map((p) => p.authorUserId));

      return posts;
    } catch (e) {
      debugPrint('❌ Error fetching posts: $e');
      if (_isNetworkError(e)) {
        throw PostServiceException(
          'Unable to connect. Please check your internet connection.',
          isNetworkError: true,
        );
      }
      throw PostServiceException('Failed to load posts. Please try again.');
    }
  }

  /// One keyset step through the browsable corpus, newest first — ids and
  /// creation instants only, never the full row.
  ///
  /// This is how Discover reaches posts the ranking engine never sees. The
  /// engine considers a bounded window (`maxCandidates`, 400 by default); the
  /// tail beyond it is walked here, `(created_at, id)` descending, resuming
  /// strictly after [after]. Keyset rather than OFFSET so the cost of page 500
  /// is the cost of page 1 — an OFFSET makes Postgres count past every row it
  /// skips, which is fine at 40 posts and a wall at a million.
  ///
  /// Narrow on purpose: most of the first probe is posts the reader has already
  /// seen in the ranked window, and fetching full rows (images, applications,
  /// applicant profiles) only to throw them away is the expensive part.
  ///
  /// [FeedKey.createdAt] is the server's own string, quoted back verbatim — a
  /// round trip through DateTime would have to agree with Postgres about time
  /// zones and sub-millisecond precision, and a cursor that is off by one
  /// microsecond skips or repeats a row.
  static Future<List<FeedKey>> probeFeedKeys({
    required PostFilters filters,
    FeedKey? after,
    int limit = 200,
  }) async {
    var query = _client
        .from('posts')
        .select('id, created_at')
        .filter('archived_at', 'is', null);
    query = _applyFilters(query, filters);
    if (after != null) {
      final at = '"${after.createdAt}"';
      query = query.or(
        'created_at.lt.$at,and(created_at.eq.$at,id.lt."${after.id}")',
      );
    }
    final rows = await query
        .order('created_at', ascending: false)
        .order('id', ascending: false)
        .limit(limit);
    return [
      for (final row in rows as List)
        FeedKey(id: row['id'].toString(), createdAt: row['created_at'].toString()),
    ];
  }

  /// Full feed rows for [ids], returned in the order given.
  ///
  /// The hydration half of [probeFeedKeys]. Postgres owes nothing to the order
  /// of an `IN` list, so the order is re-applied here; an id that no longer
  /// comes back (archived in the moment between probe and hydrate) is dropped,
  /// which is the same decision the engine makes in its own hydration.
  static Future<List<PostModel>> fetchFeedRowsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final rows = await _client
        .from('posts')
        .select(feedRowSelect)
        .inFilter('id', ids)
        .filter('archived_at', 'is', null);
    final byId = <String, PostModel>{
      for (final row in rows as List)
        row['id'].toString(): PostModel.fromJson(Map<String, dynamic>.from(row)),
    };
    final posts = [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
    await _warmReputations(posts.map((p) => p.authorUserId));
    return posts;
  }

  // NOTE: the previous _attachSettlement() read the RLS-locked `escrow` table
  // directly from the client to flag completed-but-unsettled posts ("Finalizing").
  // Removed for the S2 security lockdown (financial tables are backend-only now).
  // Phase C repopulates PostModel.payoutInProgress from the backend-derived
  // settlement state instead of a direct Supabase read.

  /// Fetch urgent request posts for top banner.
  /// Limited result set for fast UI; caller can do distance sorting.
  static Future<List<PostModel>> fetchUrgentPosts({int limit = 5}) async {
    try {
      final response = await _client
          .from('posts')
          .select(feedRowSelect)
          .filter('archived_at', 'is', null) // hide archived (soft-deleted) posts
          .eq('type', 'request')
          // Same browsing rule as Discover and Jobs. An urgent request that
          // already has a provider is not an emergency anyone can answer, and
          // listing it under "Urgent Help Needed" — and counting it in the
          // Discover badge — invited responses that would be refused.
          .inFilter('status', kBrowsableStatuses)
          .eq('is_urgent', true)
          .gt('urgent_expires_at', DateTime.now().toUtc().toIso8601String())
          .order('created_at', ascending: false)
          .limit(limit);
      final posts = (response as List)
          .map((json) => PostModel.fromJson(json))
          .toList();
      await _warmReputations(posts.map((p) => p.authorUserId));
      return posts;
    } catch (e) {
      debugPrint('❌ Error fetching urgent posts: $e');
      if (_isNetworkError(e)) {
        throw PostServiceException(
          'Unable to connect. Please check your internet connection.',
          isNetworkError: true,
        );
      }
      throw PostServiceException('Failed to load urgent posts.');
    }
  }

  /// Fetch specific posts by id (saved shortlist). Same select shape as the
  /// feed; archived posts are excluded so dead saves drop out naturally.
  static Future<List<PostModel>> fetchPostsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    try {
      final response = await _client
          .from('posts')
          .select(feedRowSelect)
          .filter('archived_at', 'is', null)
          .inFilter('id', ids);
      final posts =
          (response as List).map((json) => PostModel.fromJson(json)).toList();
      await _warmReputations(posts.map((p) => p.authorUserId));
      return posts;
    } catch (e) {
      debugPrint('❌ Error fetching posts by ids: $e');
      if (_isNetworkError(e)) {
        throw PostServiceException(
          'Unable to connect. Please check your internet connection.',
          isNetworkError: true,
        );
      }
      throw PostServiceException('Failed to load saved posts.');
    }
  }

  /// Get a single post by ID with all related data
  static Future<PostModel?> getPostById(String id) async {
    try {
      final response = await _client
          .from('posts')
          .select(feedRowSelect)
          .eq('id', id)
          .maybeSingle();

      if (response == null) return null;
      final post = PostModel.fromJson(response);
      // A post opened by id (a notification, a chat's "View") had nobody warm
      // its author's record, so the job page drew a grey bar where the trust
      // line goes and swapped in the text a moment later. Every list surface
      // warms its authors before it draws; this is the same, for one post,
      // and only when there is nothing to show yet.
      final author = post.authorUserId;
      if (author.isNotEmpty && !ReputationService.peek(author).hasValue) {
        try {
          await _warmReputations([author]);
        } catch (_) {
          // The page opens anyway; its trust line then says what it can.
        }
      }
      return post;
    } catch (e) {
      throw PostServiceException('Failed to get post: $e');
    }
  }

  /// Create a new post with optional images. Requires [currentUserId] (Supabase/Firebase user id).
  static Future<PostModel> createPost(
    PostModel post, {
    required String? currentUserId,
    List<XFile>? imageFiles,
    void Function(int completed, int total)? onImageUploadProgress,
  }) async {
    if (currentUserId == null || currentUserId.isEmpty) {
      throw PostServiceException('Sign in to create a post.');
    }
    // Kill switch. Fail-OPEN: false only when a fetched config explicitly says
    // posting is off, so an unreachable backend never stops anyone listing.
    if (!RemoteConfigService.instance.postingEnabled) {
      throw PostServiceException(
        'Posting is temporarily unavailable. Please try again shortly.',
      );
    }
    try {
      final postData = post.toJson();
      postData['author_user_id'] = currentUserId;
      postData['author_temp_id'] = '';
      if (postData['is_urgent'] == true && postData['urgent_expires_at'] == null) {
        // How long "urgent" lasts is a marketplace policy, not a constant — it
        // is the kind of number a product decision moves. Served, with the
        // shipped 1 hour as the default and offline fallback.
        //
        // Still stamped from the DEVICE clock, which remains a known weakness
        // (a wrong device clock produces a wrong window). Moving the stamp to
        // the server belongs with post creation itself, in the write
        // centralization phase — see docs/backend-centric-architecture-assessment.md.
        postData['urgent_expires_at'] = DateTime.now()
            .add(RemoteConfigService.instance.config.listings.urgentWindow)
            .toIso8601String();
      }

      // Returns the row in FEED SHAPE — same select as every read, in the SAME
      // round-trip as the insert. There is no second fetch here: PostgREST
      // resolves the author join as part of `RETURNING`.
      final postResponse = await _client
          .from('posts')
          .insert(postData)
          .select(feedRowSelect)
          .single();

      final postId = postResponse['id'] as String;
      debugPrint('✅ Post created: id=$postId author_user_id=$currentUserId');

      // Upload images if provided (optional - post succeeds even without images)
      List<String> imageUrls = [];
      if (imageFiles != null && imageFiles.isNotEmpty) {
        debugPrint('');
        debugPrint('═══════════════════════════════════════════');
        debugPrint('📤 STARTING IMAGE UPLOAD FOR POST: $postId');
        debugPrint('═══════════════════════════════════════════');
        debugPrint('📤 Number of images to upload: ${imageFiles.length}');
        // "0 of n done": the upload starts now, after the row is saved, so a
        // screen can say "Uploading photo 1 of n" while photo 1 is actually
        // going up (the uploader itself only reports each photo finished).
        onImageUploadProgress?.call(0, imageFiles.length);

        try {
          imageUrls = await StorageService.uploadMultipleImages(
            imageFiles,
            onProgress: (completed, total) {
              debugPrint('📤 Upload progress: $completed / $total');
              onImageUploadProgress?.call(completed, total);
            },
          );
          debugPrint('📤 Successfully uploaded ${imageUrls.length} images');
          
          if (imageUrls.isEmpty) {
            debugPrint('⚠️ WARNING: No images were uploaded successfully');
          }

          // Insert image URLs into post_images table
          for (int i = 0; i < imageUrls.length; i++) {
            final url = imageUrls[i];
            debugPrint('💾 Saving image ${i + 1}/${imageUrls.length} to post_images...');
            debugPrint('   URL: $url');
            
            try {
              await _client.from('post_images').insert({
                'post_id': postId,
                'image_url': url,
              });
              debugPrint('✅ Image ${i + 1} saved to post_images table');
            } catch (dbError) {
              debugPrint('❌ FAILED to save image ${i + 1} to DB: $dbError');
              // Continue with other images even if one fails
            }
          }
        } catch (e) {
          // Log error prominently but don't fail the post creation
          debugPrint('');
          debugPrint('╔═══════════════════════════════════════════╗');
          debugPrint('║ ❌ IMAGE UPLOAD FAILED                      ║');
          debugPrint('║ Error: $e');
          debugPrint('║ Post was created without images           ║');
          debugPrint('╚═══════════════════════════════════════════╝');
          debugPrint('');
        }
        
        debugPrint('═══════════════════════════════════════════');
        debugPrint('📤 IMAGE UPLOAD COMPLETE');
        debugPrint('   Total images uploaded: ${imageUrls.length}');
        debugPrint('═══════════════════════════════════════════');
        debugPrint('');
      } else {
        debugPrint('📤 No images to upload for this post');
      }

      // Parsed with the SAME fromJson the feed uses, so the card that renders
      // next is fed a real post — author id, name, avatar, M-Pesa flag, server
      // timestamp and status all present — instead of the caller's draft.
      final created = PostModel.fromJson(postResponse);

      // Warm this author's reputation before the post reaches the UI, exactly as
      // the feed does, so the trust line paints with the rest of the card rather
      // than popping in a round-trip later. Bounded and best-effort.
      await _warmReputations([created.authorUserId]);

      return created.copyWith(
        // The relation was empty at RETURNING time — images are written to
        // post_images after the insert. These are the URLs we just uploaded.
        images: imageUrls,
        // Ownership must not be able to depend on a join succeeding. The insert
        // set author_user_id to exactly this value, so asserting it here gives
        // the owner check a second, independent guarantee.
        //
        // This also means PostCard's existing "show my own name instead of '?'"
        // fallback finally works: it was gated on isCurrentUser, which could
        // never be true while the author id was empty.
        authorUserId:
            created.authorUserId.isNotEmpty ? created.authorUserId : currentUserId,
      );
    } catch (e) {
      throw PostServiceException('Failed to create post: $e');
    }
  }

  /// Create a job post. Requires [currentUserId].
  static Future<JobModel> createJob(
    JobModel job, {
    required String? currentUserId,
    List<XFile>? imageFiles,
    void Function(int completed, int total)? onImageUploadProgress,
  }) async {
    if (currentUserId == null || currentUserId.isEmpty) {
      throw PostServiceException('Sign in to create a job.');
    }
    try {
      final jobData = job.toJson();
      jobData['author_user_id'] = currentUserId;
      jobData['author_temp_id'] = '';

      // Feed shape, same round-trip — see createPost.
      final response = await _client
          .from('posts')
          .insert(jobData)
          .select(feedRowSelect)
          .single();

      final jobId = response['id'] as String;
      debugPrint('✅ Job created: id=$jobId author_user_id=$currentUserId');

      List<String> imageUrls = [];
      if (imageFiles != null && imageFiles.isNotEmpty) {
        imageUrls = await StorageService.uploadMultipleImages(
          imageFiles,
          onProgress: onImageUploadProgress,
        );

        for (final url in imageUrls) {
          await _client.from('post_images').insert({
            'post_id': jobId,
            'image_url': url,
          });
        }
      }

      final created = JobModel.fromJson(response);
      await _warmReputations([created.authorUserId]);

      return created.copyWith(
        images: imageUrls,
        authorUserId:
            created.authorUserId.isNotEmpty ? created.authorUserId : currentUserId,
      );
    } catch (e) {
      throw PostServiceException('Failed to create job: $e');
    }
  }

  /// Switch one of the author's own listings between a request and an offer.
  ///
  /// The database decides (migration 145, `trg_posts_type_change`): only the
  /// author, only request <-> offer, and only while the listing is open, with
  /// nobody chosen and nobody responded yet. The vetting guard then judges it
  /// as the new kind. The same trigger tidies what only one kind carries (an
  /// offer has no urgency; each journey's reserved answer), so the row that
  /// comes back, in feed shape and in the same round trip, is the row to show.
  ///
  /// Not wrapped in [PostServiceException]: the refusals carry Help24 markers
  /// that ErrorMapper turns into sentences, and wrapping would hide them.
  static Future<PostModel> changeType(String postId, PostType to) async {
    if (to == PostType.job) {
      throw PostServiceException('A job has its own form, so it is posted as a job.');
    }
    await SupabaseAuthBridge.ensureSessionForWriteAsync();
    final row = await _client
        .from('posts')
        .update({'type': to.name})
        .eq('id', postId)
        .select(feedRowSelect)
        .single();
    return PostModel.fromJson(row);
  }

  /// Update an existing post
  static Future<void> updatePost(String postId, Map<String, dynamic> updates) async {
    try {
      await _client
          .from('posts')
          .update(updates)
          .eq('id', postId);
    } catch (e) {
      throw PostServiceException('Failed to update post: $e');
    }
  }

  /// Delete a post and its associated images
  static Future<void> deletePost(String postId) async {
    try {
      // Get image URLs first
      final images = await _client
          .from('post_images')
          .select('image_url')
          .eq('post_id', postId);

      // Delete from storage
      if ((images as List).isNotEmpty) {
        final urls = images
            .map((img) => img['image_url'] as String)
            .toList();
        await StorageService.deleteMultipleImages(urls);
      }

      // Delete post (cascades to post_images and applications)
      await _client.from('posts').delete().eq('id', postId);
    } catch (e) {
      throw PostServiceException('Failed to delete post: $e');
    }
  }

  /// Check whether a user has any active offer posts.
  static Future<bool> hasOfferPosts(String userId) async {
    if (userId.isEmpty) return false;
    try {
      final result = await _client
          .from('posts')
          .select('id')
          .eq('author_user_id', userId)
          .eq('type', 'offer')
          .limit(1);
      return (result as List).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Every post the user has authored — ALL types, all lifecycle states,
  /// newest first. The single "my listings" query.
  ///
  /// It used to be two. This one excluded job posts (`.neq('type', 'job')`)
  /// while `UserProfileService.getAuthoredPosts` included them and re-declared
  /// the feed select by hand — so "my posts" meant different things depending on
  /// which screen asked, and one of them could never show a user their own job.
  ///
  /// The browsing filters ([kBrowsableStatuses], [FeedScope]) are deliberately
  /// NOT applied: managing your listings means seeing the assigned, completed
  /// and disputed ones too. That is the difference between a management surface
  /// and a browsing surface, and it is the reason this is a separate method
  /// rather than a scope.
  static Future<List<PostModel>> getMyPosts(
    String? currentUserId, {
    int limit = 100,
  }) async {
    if (currentUserId == null || currentUserId.isEmpty) return [];
    try {
      final response = await _client
          .from('posts')
          .select(feedRowSelect)
          .eq('author_user_id', currentUserId)
          .filter('archived_at', 'is', null)
          .order('created_at', ascending: false)
          .limit(limit);

      return (response as List)
          .map((json) => PostModel.fromJson(json))
          .toList();
    } catch (e) {
      throw PostServiceException('Failed to fetch my posts: $e');
    }
  }
}
