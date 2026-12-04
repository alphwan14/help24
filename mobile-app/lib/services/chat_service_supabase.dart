import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';

// Backend calls go through the authenticated client: it attaches the Firebase
// ID token the server binds identity from, so the ownership checks in each
// backend service actually mean something. See api_client.dart.
import 'api_client.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../config/api_config.dart';
import '../models/chat_person.dart';
import '../models/post_model.dart';
import '../utils/time_utils.dart';
import 'chat_attachments.dart';
import 'chat_resolution.dart';
import 'chat_store.dart';
import 'delivery_receipts.dart';
import 'supabase_auth_bridge.dart';
import 'notification_service.dart';

/// Outcome of a delete-for-everyone attempt. Distinct cases so the UI can show
/// an accurate message: [windowExpired] is the sender's 15-minute rule;
/// [failed] is a server/RLS/network failure and must NOT be blamed on the window.
enum DeleteForEveryoneResult { success, windowExpired, failed }

/// What one tick of the conversation-list stream should publish.
enum ConversationEmission {
  /// The server answered — publish the list, whatever its length.
  list,

  /// The fetch failed and we have never had a list. Publish the error so the
  /// listener can stop its skeleton and say "couldn't load" honestly.
  error,

  /// The fetch failed but a good list is already on screen. Publish NOTHING.
  silence,
}

/// AN ERROR IS NOT AN EMPTINESS.
///
/// The conversation stream used to answer a failed fetch with `add([])` — a
/// dead network published to every listener as the fact "you have no
/// conversations". AppProvider believed it, replaced the list, and wrote the
/// empty list to disk, destroying the cached history. The poll runs every
/// 15–60s and never pauses offline, so losing signal emptied the Messages tab
/// and its cache within one tick: months of chats replaced by "No internet
/// connection", with no way back until a successful fetch.
///
/// The rule is stated here, as a pure function, because it is the load-bearing
/// decision in the app's offline-first messaging promise and deserves to be
/// checkable without a network. `ChatSync` applies it: a failed sync writes
/// nothing to the chat database, and is reported only while the database has
/// never held a list for this account.
///
/// The same rule, one level down, is what the "?" names broke: a sync whose
/// profile read failed is a PARTIAL answer, and a partial answer must not be
/// stored as if it were whole. People who could not be read keep what the
/// phone already knew.
ConversationEmission conversationEmissionFor({
  required bool fetchSucceeded,
  required bool hasDeliveredList,
}) {
  if (fetchSucceeded) return ConversationEmission.list;
  return hasDeliveredList
      ? ConversationEmission.silence
      : ConversationEmission.error;
}

/// Supabase-only messaging: chats + chat_messages.
/// Conversation list: plain reads, written into `ChatStore` by `ChatSync`
/// (polled + nudged by realtime, since Realtime can't filter user1 OR user2).
/// Individual chat messages: Supabase Realtime channel (instant delivery).
class ChatServiceSupabase {
  static SupabaseClient get _client => Supabase.instance.client;

  /// THE POST-CONTEXT SELECT. Every read of a `chats` row that will end up in
  /// front of a user goes through this.
  ///
  /// A conversation associated with a post must show that post's name wherever
  /// it is rendered — the Messages row, the chat header banner, "View post",
  /// "Job status". That invariant is only as good as the weakest read, and the
  /// app had four hand-written selects: two joined `posts`, two did not. The
  /// notifications list picked one of the two that did not, so a post-scoped
  /// chat opened from the bell rendered as though it had no post at all.
  ///
  /// Single-sourced so a new call site cannot quietly reintroduce that.
  static const String chatRowSelect = '*, posts!chats_post_id_fkey(title)';

  /// The post title embedded by [chatRowSelect], or null when the chat has no
  /// post (`post_id IS NULL`) — which is a real answer, not a missing one, and
  /// must never be replaced with an invented name.
  static String? postTitleOf(Map<String, dynamic>? row) {
    final posts = row?['posts'];
    if (posts is! Map) return null;
    final title = posts['title'];
    if (title is! String) return null;
    final trimmed = title.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// The post id on a chat row, or null for a general conversation.
  static String? postIdOf(Map<String, dynamic>? row) {
    final id = row?['post_id']?.toString().trim();
    return (id == null || id.isEmpty) ? null : id;
  }

  /// Get or create a chat by (user1, user2, post_id). postId and jobId map to post_id (uuid or null).
  static Future<Conversation> createChat({
    required String user1Id,
    required String user2Id,
    required String currentUserId,
    String initialMessage = '',
    String? postId,
    String? jobId,
    /// The post's name, when the caller already knows it. Carried onto the
    /// returned [Conversation] so the Messages tab renders the 📌 the instant
    /// the row exists — see the note at the return site.
    String? postTitle,
  }) async {
    final idA = user1Id.trim();
    final idB = user2Id.trim();
    // Reader and writer MUST order the pair identically or the lookup misses an
    // existing conversation and inserts a duplicate — hence one shared source.
    final pair = canonicalPair(idA, idB);
    if (pair == null) {
      if (idA.isEmpty || idB.isEmpty) {
        throw ChatServiceException('Cannot create chat with empty participant id');
      }
      throw ChatServiceException('Cannot create chat with same participant ids');
    }
    String u1 = pair.user1;
    String u2 = pair.user2;
    final postIdUuid = _parseUuid(postId ?? jobId);
    debugPrint('ChatServiceSupabase createChat: ordered user1_id=$u1 user2_id=$u2');

    try {
      // Prevent duplicates: always check canonical pair first.
      final existing = await _findExistingChat(
        user1Ordered: u1,
        user2Ordered: u2,
        postIdUuid: postIdUuid,
      );

      late Map<String, dynamic> row;
      late String chatId;
      if (existing != null) {
        row = existing as Map<String, dynamic>;
        chatId = (row['id'] ?? '').toString();
      } else {
        debugPrint('ChatServiceSupabase createChat: inserting ordered user1_id=$u1 user2_id=$u2');
        try {
          final res = await _insertChatRow(
            user1: u1,
            user2: u2,
            postIdUuid: postIdUuid,
            initialMessage: initialMessage,
          );
          row = res as Map<String, dynamic>;
          chatId = (row['id'] ?? '').toString();
        } on PostgrestException catch (e) {
          if (e.code == '23514' && (e.message.contains('chats_user_order'))) {
            // Defensive fallback: retry once with swapped order if DB ordering differs.
            final su1 = u2;
            final su2 = u1;
            debugPrint(
              'ChatServiceSupabase createChat: chats_user_order violation, retry swap user1_id=$su1 user2_id=$su2',
            );
            u1 = su1;
            u2 = su2;
            final retried = await _insertChatRow(
              user1: u1,
              user2: u2,
              postIdUuid: postIdUuid,
              initialMessage: initialMessage,
            );
            row = retried as Map<String, dynamic>;
            chatId = (row['id'] ?? '').toString();
            // Recovered by retrying with swapped order.
          }
          // Race-safe duplicate prevention: if another request inserted first, re-fetch.
          else if (e.code == '23505' || (e.message.toLowerCase().contains('duplicate'))) {
            final racedExisting = await _findExistingChat(
              user1Ordered: u1,
              user2Ordered: u2,
              postIdUuid: postIdUuid,
            );
            if (racedExisting != null) {
              row = racedExisting as Map<String, dynamic>;
              chatId = (row['id'] ?? '').toString();
            } else {
              rethrow;
            }
          } else {
            rethrow;
          }
        }
      }

      final otherId = u1 == currentUserId ? u2 : u1;
      final profile = await _getUserProfile(otherId, currentUserId: currentUserId);

      return Conversation(
        id: chatId,
        participantId: otherId,
        userName: profile.name,
        userAvatar: profile.avatarUrl,
        lastMessage: (row['last_message'] as String? ?? '').toString(),
        lastMessageTime: parseServerTime(row['updated_at']),
        unreadCount: 0,
        postId: postIdOf(row),
        // The INSERT returns the row it wrote, which carries `post_id` but no
        // embedded `posts` — so a freshly created post-scoped chat used to
        // reach AppProvider.updateConversation with an id and no name, and the
        // Messages tab showed it without its 📌 until the next poll (up to 60s).
        // The caller already knows the title in every post-scoped entry point;
        // it is passed in rather than costing a second round trip on the send
        // path, and falls back to the join for the resolved-existing case.
        postTitle: postTitle ?? postTitleOf(row),
      );
    } catch (e) {
      debugPrint('ChatServiceSupabase createChat: $e');
      rethrow;
    }
  }

  /// Read-only: does a conversation already exist for this key?
  ///
  /// CREATES NOTHING. Exists so `ChatScreen` can answer "is there a
  /// conversation?" when it opens, instead of discovering the answer on first
  /// send — see `chat_resolution.dart` (§D1).
  ///
  /// `ok` distinguishes "asked and there is none" (`ok: true, row: null`) from
  /// "could not ask" (`ok: false`). Callers MUST NOT treat the second as an
  /// absence: offline, that would offer to start a second conversation
  /// alongside one that already exists.
  ///
  /// [postId] scopes the lookup exactly as the DB does — `post_id = X` and
  /// `post_id IS NULL` are different conversations, enforced by
  /// `idx_chats_unique_post` and `idx_chats_unique_null`.
  static Future<({Map<String, dynamic>? row, bool ok})> findExistingChat({
    required String user1Id,
    required String user2Id,
    String? postId,
  }) async {
    final pair = canonicalPair(user1Id, user2Id);
    if (pair == null) return (row: null, ok: true);
    try {
      final row = await _findExistingChat(
        user1Ordered: pair.user1,
        user2Ordered: pair.user2,
        postIdUuid: _parseUuid(postId),
      );
      return (row: row, ok: true);
    } catch (e) {
      debugPrint('ChatServiceSupabase findExistingChat: lookup FAILED - $e');
      return (row: null, ok: false);
    }
  }

  /// Read-only: the most recently ACTIVE conversation with this person, across
  /// every post context.
  ///
  /// CREATES NOTHING. Used by Provider Profile → Message, which carries no post
  /// context: rather than always targeting the general (`post_id IS NULL`)
  /// conversation, "message this provider" continues the conversation you were
  /// already having. Product decision, not an identity change — `post_id`
  /// remains part of conversation identity and contextual entry points still
  /// resolve their own specific post.
  ///
  /// "Active" means a message has actually been sent (`last_message != ''`),
  /// which is the same filter the Messages tab lists by. Empty rows left behind
  /// by a failed first send are therefore never adopted as "the conversation".
  /// When there is no active conversation, `row` is null and the caller falls
  /// back to the general conversation.
  static Future<({Map<String, dynamic>? row, bool ok})> findMostRecentChatForPair({
    required String userAId,
    required String userBId,
  }) async {
    final pair = canonicalPair(userAId, userBId);
    if (pair == null) return (row: null, ok: true);
    try {
      final rows = await _client
          .from('chats')
          .select(chatRowSelect)
          .eq('user1', pair.user1)
          .eq('user2', pair.user2)
          .neq('last_message', '')
          .order('updated_at', ascending: false)
          .limit(1);
      final list = rows as List;
      return (
        row: list.isEmpty ? null : list.first as Map<String, dynamic>,
        ok: true,
      );
    } catch (e) {
      debugPrint('ChatServiceSupabase findMostRecentChatForPair: FAILED - $e');
      return (row: null, ok: false);
    }
  }

  static Future<Map<String, dynamic>?> _findExistingChat({
    required String user1Ordered,
    required String user2Ordered,
    required String? postIdUuid,
  }) async {
    // Joined, not bare: this is the lookup the contextual entry points use, and
    // it must be able to RECOVER the post title on its own rather than trusting
    // every caller to have carried one. `findMostRecentChatForPair` already
    // joined; these two diverged and only one of them could name its post.
    var query = _client
        .from('chats')
        .select(chatRowSelect)
        .eq('user1', user1Ordered)
        .eq('user2', user2Ordered);
    if (postIdUuid != null) {
      query = query.eq('post_id', postIdUuid);
    } else {
      query = query.isFilter('post_id', null);
    }
    final existing = await query.maybeSingle();
    return existing as Map<String, dynamic>?;
  }

  static Future<dynamic> _insertChatRow({
    required String user1,
    required String user2,
    required String? postIdUuid,
    required String initialMessage,
  }) async {
    final insert = <String, dynamic>{
      'user1': user1,
      'user2': user2,
      'last_message': initialMessage.isEmpty ? '' : _truncate(initialMessage),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
    if (postIdUuid != null) insert['post_id'] = postIdUuid;
    return _client.from('chats').insert(insert).select(chatRowSelect).single();
  }

  static final _uuidRegex = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );

  static String? _parseUuid(String? s) {
    if (s == null || s.isEmpty) return null;
    return _uuidRegex.hasMatch(s) ? s : null;
  }

  static String _truncate(String s, [int max = 200]) {
    if (s.length <= max) return s;
    return '${s.substring(0, max)}…';
  }

  // ── Conversation list: plain reads, written into ChatStore by ChatSync ──────
  //
  // These used to be a self-polling stream (`watchConversations`) that built
  // finished `Conversation`s — names included — and handed them to the UI,
  // which saved whatever it was given. A failed profile lookup inside it
  // became the name '?' on every row, on screen and on disk. The reads are now
  // separate and honest: rows, and people, each of which either answers or
  // THROWS. Deciding what an absent answer means is `ChatSync`'s job, and its
  // answer is "keep what the phone already knew".

  /// One `chats` row, as the conversation list needs it, for viewer [me].
  /// Pure — shared with the background push path, which has no client.
  static ChatRowSnapshot rowSnapshotOf(Map<String, dynamic> map, String me) {
    final user1 = map['user1'] as String? ?? '';
    final user2 = map['user2'] as String? ?? '';
    final isUser1 = user1 == me;
    final raw = map['updated_at']?.toString() ?? '';
    return ChatRowSnapshot(
      id: (map['id'] ?? '').toString(),
      participantId: isUser1 ? user2 : user1,
      lastMessage: map['last_message'] as String? ?? '',
      updatedAt: parseServerTime(map['updated_at']),
      serverUpdatedAt: raw,
      // user1_unread_count / user2_unread_count come from migration 025.
      unreadCount: ((isUser1 ? map['user1_unread_count'] : map['user2_unread_count']) as int?) ?? 0,
      postId: postIdOf(map),
      postTitle: postTitleOf(map),
    );
  }

  /// A page of [me]'s conversations, most recently active first. THROWS on any
  /// failure — a failed read is never an empty list (see
  /// [conversationEmissionFor]).
  ///
  /// Only chats where a message has been sent (`last_message <> ''`): empty
  /// rows are created ahead of a first send and are not conversations yet.
  static Future<List<ChatRowSnapshot>> fetchConversationRows(
    String me, {
    int limit = 50,
    int offset = 0,
  }) async {
    if (me.isEmpty) return const [];
    final response = await _client
        .from('chats')
        .select(chatRowSelect)
        .or('user1.eq.$me,user2.eq.$me')
        .neq('last_message', '')
        .order('updated_at', ascending: false)
        .range(offset, offset + limit - 1);
    return [
      for (final row in response as List)
        rowSnapshotOf(Map<String, dynamic>.from(row as Map), me),
    ];
  }

  /// The columns a person is drawn from.
  static const String personSelect =
      'id, name, avatar_url, profile_image, profession, last_seen';

  /// A `users` row as a [ChatPerson]. The name is the profile name, else the
  /// email's local part — and otherwise ABSENT. Never '?'. Pure.
  static ChatPerson personFromUserRow(Map<String, dynamic> map) {
    final name = map['name']?.toString().trim() ?? '';
    final email = map['email']?.toString().trim() ?? '';
    final local = email.contains('@') ? email.split('@').first.trim() : '';
    final avatar = map['avatar_url']?.toString().trim() ?? '';
    final image = map['profile_image']?.toString().trim() ?? '';
    final profession = map['profession']?.toString().trim() ?? '';
    return ChatPerson(
      id: map['id']?.toString() ?? '',
      name: ChatPeople.knownOrNull(name.isNotEmpty ? name : local),
      avatarUrl: avatar.isNotEmpty ? avatar : (image.isNotEmpty ? image : null),
      profession: profession.isEmpty ? null : profession,
      lastSeen: parseServerTimeOrNull(map['last_seen']),
    );
  }

  /// Profiles for [userIds], 100 per request. THROWS when any request fails:
  /// the caller must be able to tell "this person has no photo" from "we could
  /// not ask", and only the first may change what is stored.
  static Future<Map<String, ChatPerson>> fetchProfiles(Iterable<String> userIds) async {
    final unique = userIds.where((id) => id.isNotEmpty).toSet().toList();
    final out = <String, ChatPerson>{};
    for (var i = 0; i < unique.length; i += 100) {
      final chunk = unique.sublist(i, i + 100 > unique.length ? unique.length : i + 100);
      // Other people come from public_profiles, never users (migration 123).
      final rows = await _client.from('public_profiles').select(personSelect).inFilter('id', chunk);
      for (final row in rows as List) {
        final person = personFromUserRow(Map<String, dynamic>.from(row as Map));
        if (person.id.isNotEmpty) out[person.id] = person;
      }
    }
    return out;
  }

  static const int _messagesPageSize = 30;

  /// Fetches the latest [limit] messages (newest first from DB), returned in chronological order.
  /// [before] optional cursor (ISO8601 created_at) to load older messages.
  /// Returns (messages in chronological order, hasMore).
  static Future<({List<Message> messages, bool hasMore})> getMessagesPage(
    String chatIdParam,
    String currentUserId, {
    int limit = _messagesPageSize,
    String? before,
  }) async {
    try {
      return await fetchMessagesPage(chatIdParam, currentUserId, limit: limit, before: before);
    } catch (e) {
      debugPrint('ChatServiceSupabase getMessagesPage: $e');
      return (messages: <Message>[], hasMore: false);
    }
  }

  /// [getMessagesPage] that THROWS on failure — for sync, which must not
  /// record "thread fetched" when nothing was.
  static Future<({List<Message> messages, bool hasMore})> fetchMessagesPage(
    String chatIdParam,
    String currentUserId, {
    int limit = _messagesPageSize,
    String? before,
  }) async {
    if (chatIdParam.isEmpty) return (messages: <Message>[], hasMore: false);
    var query = _client
        .from('chat_messages')
        .select()
        .eq('chat_id', chatIdParam);
    if (before != null && before.isNotEmpty) {
      query = query.lt('created_at', before);
    }
    final res = await query
        .order('created_at', ascending: false)
        .limit(limit);
    final rows = res as List;
    final list = rows
        .map((e) => messageFromRow(e as Map<String, dynamic>, chatIdParam, currentUserId))
        .toList();
    list.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return (messages: list, hasMore: list.length >= limit);
  }

  /// Fetch messages for a single chat. Ordered by created_at ascending. No Realtime.
  /// Kept for backward compatibility; prefer [getMessagesPage] for pagination.
  static Future<List<Message>> getMessages(String chatIdParam, String currentUserId) async {
    final result = await getMessagesPage(chatIdParam, currentUserId);
    return result.messages;
  }

  static Message messageFromRow(Map<String, dynamic> row, String chatIdParam, String currentUserId) {
    final id = (row['id'] ?? '').toString();
    final senderId = (row['sender_id'] ?? '').toString();
    final content = (row['content'] ?? row['message'] ?? '').toString();
    final type = (row['type'] ?? 'text').toString();
    // UTC-normalised: REST sends an offset designator, Realtime/WAL often does
    // not. parseServerTime makes both paths yield the same instant.
    final createdAt = parseServerTime(row['created_at']);
    final map = <String, dynamic>{
      'id': id,
      'conversation_id': chatIdParam,
      'chat_id': chatIdParam,
      'sender_id': senderId,
      'content': content,
      'message': content,
      'type': type,
      'created_at': toServerTime(createdAt),
      'status': (row['status'] ?? 'sent').toString(),
      if (row['seen_at'] != null) 'seen_at': row['seen_at'].toString(),
      // Absent on a server without migration 120 — the message then simply
      // stays at one tick.
      if (row[DeliveryReceipts.column] != null)
        DeliveryReceipts.column: row[DeliveryReceipts.column].toString(),
    };
    if (row['latitude'] != null) map['latitude'] = (row['latitude'] as num).toDouble();
    if (row['longitude'] != null) map['longitude'] = (row['longitude'] as num).toDouble();
    if (row['live_until'] != null) map['live_until'] = row['live_until'].toString();
    if (row['attachment_url'] != null) map['attachment_url'] = row['attachment_url'].toString();
    if (row['deleted_for_everyone'] != null) {
      map['deleted_for_everyone'] = row['deleted_for_everyone'] as bool;
    }
    if (row['reply_to_id']      != null) map['reply_to_id']      = row['reply_to_id'].toString();
    if (row['reply_to_sender']  != null) map['reply_to_sender']  = row['reply_to_sender'].toString();
    if (row['reply_to_preview'] != null) map['reply_to_preview'] = row['reply_to_preview'].toString();
    return Message.fromJson(map, currentUserId);
  }

  /// Case-insensitive text search within one chat. Excludes tombstones
  /// (deleted_for_everyone is NOT NULL DEFAULT false per migration 042).
  /// Newest matches first.
  static Future<List<Message>> searchMessages(
    String chatId,
    String currentUserId,
    String query, {
    int limit = 50,
  }) async {
    final q = query.trim();
    if (chatId.isEmpty || q.isEmpty) return [];
    try {
      final escaped = q.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_');
      final res = await _client
          .from('chat_messages')
          .select()
          .eq('chat_id', chatId)
          .eq('type', 'text')
          .neq('deleted_for_everyone', true)
          .ilike('content', '%$escaped%')
          .order('created_at', ascending: false)
          .limit(limit);
      return (res as List)
          .map((e) => messageFromRow(e as Map<String, dynamic>, chatId, currentUserId))
          .toList();
    } catch (e) {
      debugPrint('ChatServiceSupabase searchMessages: $e');
      return [];
    }
  }

  /// Mark all unread messages (not sent by current user) as seen,
  /// and reset this user's unread counter in the chats row.
  /// Call when the user opens a chat or new messages arrive while they are viewing it.
  static Future<void> markMessagesSeen(String chatId, String currentUserId) async {
    if (chatId.isEmpty || currentUserId.isEmpty) return;
    // The person is looking at the chat: its notification goes, as in WhatsApp.
    unawaited(NotificationService.clearChatNotification(chatId));
    try {
      // Mark individual message rows as seen.
      await _client
          .from('chat_messages')
          .update({
            'status': 'seen',
            'seen_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('chat_id', chatId)
          .neq('sender_id', currentUserId)
          .neq('status', 'seen');

    } catch (e) {
      debugPrint('ChatServiceSupabase markMessagesSeen (status update): $e');
      return;
    }

    // Reset unread counter — only works after migration 025 is applied.
    try {
      final chatRow = await _client
          .from('chats')
          .select('user1, user2')
          .eq('id', chatId)
          .maybeSingle();
      if (chatRow == null) return;
      final isUser1 = (chatRow['user1'] as String?) == currentUserId;
      final countCol = isUser1 ? 'user1_unread_count' : 'user2_unread_count';
      await _client.from('chats').update({countCol: 0}).eq('id', chatId);
    } catch (_) {
      // Column doesn't exist yet (migration 025 pending). Safe to ignore.
    }
  }

  /// Broadcast that the current user is typing. Debounce in the UI — don't call on every keystroke.
  static Future<void> setTyping(String chatId, String userId) async {
    if (chatId.isEmpty || userId.isEmpty) return;
    try {
      await _client.from('chats').update({
        'typing_user_id': userId,
        'typing_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatId);
    } catch (e) {
      debugPrint('ChatServiceSupabase setTyping: $e');
    }
  }

  /// Clear typing state (called on send or after idle timeout).
  static Future<void> clearTyping(String chatId, String userId) async {
    if (chatId.isEmpty || userId.isEmpty) return;
    try {
      // Only clear if this user is the one currently marked as typing.
      await _client
          .from('chats')
          .update({'typing_user_id': null, 'typing_at': null})
          .eq('id', chatId)
          .eq('typing_user_id', userId);
    } catch (e) {
      debugPrint('ChatServiceSupabase clearTyping: $e');
    }
  }

  /// Returns true when the other participant has been typing within the last 4 seconds.
  static Future<bool> isOtherUserTyping(String chatId, String currentUserId) async {
    if (chatId.isEmpty) return false;
    try {
      final r = await _client
          .from('chats')
          .select('typing_user_id, typing_at')
          .eq('id', chatId)
          .single();
      final map = r as Map<String, dynamic>;
      final typingUser = map['typing_user_id']?.toString();
      final typingAt = map['typing_at'] != null
          ? DateTime.tryParse(map['typing_at'].toString())
          : null;
      if (typingUser == null || typingUser.isEmpty || typingUser == currentUserId || typingAt == null) {
        return false;
      }
      return DateTime.now().difference(typingAt.toLocal()).inSeconds < 4;
    } catch (e) {
      return false;
    }
  }

  /// Real-time stream of messages for a single chat using Supabase Realtime.
  /// Initial load fetches the page; subsequent events are applied incrementally
  /// from the realtime payload — no full re-fetch per message (eliminates N
  /// round-trips after initial load).
  /// The caller should cancel the subscription in dispose().
  /// Live message stream for one chat.
  ///
  /// Delivery contract: a row inserted or updated by ANY participant lands in
  /// this stream while the screen stays open — no reopen, no poll.
  ///
  /// Resilience, learned from a production outage where the thread only ever
  /// populated from the initial REST fetch:
  ///  • INSERT and UPDATE get their OWN channels. Postgres-changes bindings are
  ///    validated per channel, so one rejected binding used to fail the whole
  ///    channel and silently take new-message delivery down with it. Split, a
  ///    degraded UPDATE path can never cost us new messages.
  ///  • The JWT is resolved BEFORE subscribing. Realtime authorises the socket
  ///    at join time; joining before the Firebase→Supabase exchange finished
  ///    joined as `anon`, RLS rejected it, and the channel died permanently.
  ///  • channelError / timedOut / closed schedule a re-subscribe with capped
  ///    exponential backoff instead of leaving a dead socket.
  ///  • Every successful (re)join triggers ONE catch-up fetch to heal the gap
  ///    that existed while disconnected. This is reconciliation on a lifecycle
  ///    edge, not polling — nothing runs on a timer.
  ///  • Channel topics are unique per subscription, so opening the same chat
  ///    twice (deep link over an open thread) cannot collide on one topic.
  static Stream<List<Message>> watchMessages(
    String chatId,
    String currentUserId,
  ) {
    if (chatId.isEmpty) return Stream.value([]);

    final controller = StreamController<List<Message>>.broadcast();
    final messages = <Message>[];
    final topicSuffix = DateTime.now().microsecondsSinceEpoch;

    RealtimeChannel? insertChannel;
    RealtimeChannel? updateChannel;
    Timer? retryTimer;
    Timer? stabilityTimer;
    var retryAttempt = 0;
    var disposed = false;
    var resyncing = false;
    DateTime? lastResyncAt;
    // Bumped on every (re)subscribe. Status callbacks carry the generation they
    // were created with, so callbacks from channels we have already torn down
    // (removeChannel fires `closed`) can't schedule retries for the live one.
    var generation = 0;

    void emit() {
      if (!controller.isClosed) controller.add(List.of(messages));
    }

    /// Insert-or-replace by id, keeping the thread in chronological order.
    /// Idempotent: realtime redelivery and a catch-up fetch covering the same
    /// row converge to one entry, so nothing double-renders.
    void upsert(Message msg, {bool insertIfMissing = true}) {
      if (msg.id.isEmpty) return;
      final idx = messages.indexWhere((m) => m.id == msg.id);
      if (idx != -1) {
        messages[idx] = msg;
      } else {
        if (!insertIfMissing) return;
        messages.add(msg);
        messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      }
      emit();
    }

    /// One-shot reconciliation: pulls the latest page and merges it in. Used
    /// for the first load and after every reconnect.
    Future<void> resync({bool force = false}) async {
      if (disposed || resyncing) return;
      // Throttle: a server that rejects our bindings can flap subscribed→error
      // repeatedly, and each rejoin would otherwise fire a REST fetch.
      final since = lastResyncAt;
      if (!force && since != null &&
          DateTime.now().difference(since) < const Duration(seconds: 5)) {
        return;
      }
      lastResyncAt = DateTime.now();
      resyncing = true;
      try {
        final result = await getMessagesPage(chatId, currentUserId);
        if (disposed) return;
        var changed = false;
        for (final m in result.messages) {
          final idx = messages.indexWhere((e) => e.id == m.id);
          if (idx == -1) {
            messages.add(m);
            changed = true;
          } else if (messages[idx] != m) {
            messages[idx] = m;
            changed = true;
          }
        }
        if (changed) {
          messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        }
        // Always emit the first load so the screen can leave its spinner even
        // when the thread is empty.
        emit();
      } catch (e) {
        debugPrint('ChatServiceSupabase watchMessages resync: $e');
        // Surface the failure ONLY when we have nothing to show. With messages
        // already on screen (cache or an earlier page) a failed refresh is a
        // non-event; with none, the screen must say "couldn't load" instead of
        // rendering the empty state, which reads as "this chat has no messages"
        // and is simply untrue.
        if (!disposed && messages.isEmpty && !controller.isClosed) {
          controller.addError(e);
        }
      } finally {
        resyncing = false;
      }
    }

    void handleRow(PostgresChangePayload payload, {required bool isInsert}) {
      try {
        final row = Map<String, dynamic>.from(payload.newRecord);
        if (row.isEmpty) return;
        // An UPDATE for a row we have not loaded yet (older page) is not worth
        // materialising; an INSERT always is.
        upsert(
          messageFromRow(row, chatId, currentUserId),
          insertIfMissing: isInsert,
        );
      } catch (e) {
        debugPrint('ChatServiceSupabase watchMessages payload: $e');
      }
    }

    // Declared late so scheduleRetry/onStatus (defined below) can re-enter it.
    late final Future<void> Function() subscribeAll;

    void scheduleRetry(String reason) {
      if (disposed || retryTimer != null) return;
      retryAttempt = retryAttempt >= 5 ? 5 : retryAttempt + 1;
      final delay = Duration(seconds: 1 << (retryAttempt - 1)); // 1,2,4,8,16s
      debugPrint(
        'ChatServiceSupabase watchMessages: $reason - resubscribing in '
        '${delay.inSeconds}s (attempt $retryAttempt)',
      );
      retryTimer = Timer(delay, () {
        retryTimer = null;
        if (!disposed) unawaited(subscribeAll());
      });
    }

    void teardownChannels() {
      final oldInsert = insertChannel;
      final oldUpdate = updateChannel;
      insertChannel = null;
      updateChannel = null;
      if (oldInsert != null) _client.removeChannel(oldInsert);
      if (oldUpdate != null) _client.removeChannel(oldUpdate);
    }

    void onStatus(
      String label,
      int gen,
      RealtimeSubscribeStatus status,
      Object? error,
    ) {
      // Ignore late callbacks from a superseded subscription.
      if (disposed || gen != generation) return;
      debugPrint(
        'ChatServiceSupabase watchMessages[$label] status: $status error: $error',
      );
      switch (status) {
        case RealtimeSubscribeStatus.subscribed:
          // Joined (or re-joined): heal whatever we missed while away.
          unawaited(resync());
          // Only clear the backoff once the join has PROVEN stable. A server
          // that accepts the join then immediately rejects the binding (e.g.
          // the table is not in the realtime publication) would otherwise reset
          // the backoff every cycle and spin a hot retry loop.
          stabilityTimer?.cancel();
          stabilityTimer = Timer(const Duration(seconds: 8), () {
            if (!disposed && gen == generation) retryAttempt = 0;
          });
          break;
        case RealtimeSubscribeStatus.channelError:
        case RealtimeSubscribeStatus.timedOut:
        case RealtimeSubscribeStatus.closed:
          stabilityTimer?.cancel();
          stabilityTimer = null;
          scheduleRetry('$label $status');
          break;
      }
    }

    subscribeAll = () async {
      if (disposed) return;
      final gen = ++generation; // invalidates callbacks from the old channels
      teardownChannels();

      // Realtime authorises the socket at JOIN time. Resolve the Supabase JWT
      // first, otherwise the channel joins as `anon`, RLS rejects it and the
      // subscription is dead for the life of the screen.
      try {
        await SupabaseAuthBridge.ensureSessionAsync();
      } catch (e) {
        debugPrint('ChatServiceSupabase watchMessages auth: $e');
      }
      if (disposed || gen != generation) return;

      final filter = PostgresChangeFilter(
        type: PostgresChangeFilterType.eq,
        column: 'chat_id',
        value: chatId,
      );

      insertChannel = _client
          .channel('chat_messages_ins:$chatId:$topicSuffix')
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'chat_messages',
            filter: filter,
            callback: (p) => handleRow(p, isInsert: true),
          )
          .subscribe((status, [error]) => onStatus('insert', gen, status, error));

      updateChannel = _client
          .channel('chat_messages_upd:$chatId:$topicSuffix')
          .onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'chat_messages',
            filter: filter,
            callback: (p) => handleRow(p, isInsert: false),
          )
          .subscribe((status, [error]) => onStatus('update', gen, status, error));
    };

    unawaited(resync());
    unawaited(subscribeAll());

    controller.onCancel = () {
      disposed = true;
      retryTimer?.cancel();
      retryTimer = null;
      stabilityTimer?.cancel();
      stabilityTimer = null;
      teardownChannels();
    };

    return controller.stream;
  }

  /// THE CONVERSATION-LIST PREVIEW FOR A MESSAGE, by type.
  ///
  /// The same words in two places: written to `chats.last_message` when a
  /// message is sent, and shown on the Messages tab while it is still queued.
  /// Single-sourced so an unsent photo does not read "Image" offline and
  /// something else the moment it is delivered.
  static String previewFor({required String type, required String content}) {
    switch (type) {
      case 'location':
        return _truncate(content == 'Location' ? 'Location' : '📍 $content');
      case 'location_request':
        return '📍 Location requested';
      default:
        return _truncate(content);
    }
  }

  /// The `content` an attachment row is written with: the caption when there
  /// is one, else the type's own word. Shared with the outbox so a queued
  /// photo renders exactly as its server row will.
  static String attachmentContent(String type, String caption) {
    final trimmed = caption.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return type == 'image' ? 'Image' : 'File';
  }

  /// Insert one `chat_messages` row — IDEMPOTENTLY when [clientMessageId] is
  /// given.
  ///
  /// WHY THE CLIENT CHOOSES THE ID
  /// -----------------------------
  /// A queued message is retried, and a retry cannot know whether the previous
  /// attempt landed: the insert may have committed and only its response been
  /// lost to the network dropping, or the app may have been killed between the
  /// insert and the outbox forgetting the message. Without an identity the
  /// retry inserted a second row — the recipient saw the message twice.
  ///
  /// `chat_messages.id` is a uuid primary key whose default only applies when
  /// none is supplied, so the outbox supplies the one it minted when the
  /// message was composed. A second insert of the same message then fails on
  /// the primary key (23505), and that failure IS the proof it already exists:
  /// the row is read back and returned as this attempt's result. No schema
  /// change, and RLS is untouched — the row is still only insertable by a
  /// participant, and read back only if the caller may see it.
  static Future<Map<String, dynamic>> _insertMessageRow(
    Map<String, dynamic> insert, {
    String? clientMessageId,
  }) async {
    if (clientMessageId == null) {
      return await _client.from('chat_messages').insert(insert).select().single();
    }
    try {
      final row = await _client
          .from('chat_messages')
          .insert({...insert, 'id': clientMessageId})
          .select()
          .single();
      debugPrint('[OUTBOX][INSERT] stored id=${row['id']} client=$clientMessageId '
          'type=${insert['type']}');
      return row;
    } on PostgrestException catch (e) {
      if (e.code != '23505') rethrow;
      final existing = await _client
          .from('chat_messages')
          .select()
          .eq('id', clientMessageId)
          .maybeSingle();
      if (!isReplayOf(existing, insert)) rethrow;
      debugPrint('[OUTBOX][IDEMPOTENT] id=$clientMessageId already stored - '
          'treating the retry as delivered');
      return existing!;
    }
  }

  /// Whether [existing] — the row already stored under a retried message's id
  /// — is that same message: same chat, same sender. Anything else is a
  /// genuine conflict and must surface, never be adopted as "ours".
  @visibleForTesting
  static bool isReplayOf(
    Map<String, dynamic>? existing,
    Map<String, dynamic> insert,
  ) {
    if (existing == null) return false;
    return existing['chat_id']?.toString() == insert['chat_id']?.toString() &&
        existing['sender_id']?.toString() == insert['sender_id']?.toString();
  }

  /// Send text message.
  static Future<Message> sendMessage({
    required String chatIdParam,
    required String senderId,
    required String content,
    String? replyToId,
    String? replyToSender,
    String? replyToPreview,
    String? clientMessageId,
  }) async {
    final text = content.trim();
    if (text.isEmpty) throw ChatServiceException('Message cannot be empty');
    try {
      final insert = <String, dynamic>{
        'chat_id': chatIdParam,
        'sender_id': senderId,
        'content': text,
        'type': 'text',
        if (replyToId      != null) 'reply_to_id':      replyToId,
        if (replyToSender  != null) 'reply_to_sender':  replyToSender,
        if (replyToPreview != null) 'reply_to_preview': replyToPreview,
      };
      final row = await _insertMessageRow(insert, clientMessageId: clientMessageId);
      debugPrint('[CHAT_NOTIFY][SEND] chat_id=$chatIdParam sender_id=$senderId');
      await _client.from('chats').update({
        'last_message': previewFor(type: 'text', content: text),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatIdParam);
      // Fire-and-forget push notification to recipient.
      unawaited(_notifyBackend(chatId: chatIdParam, senderId: senderId, preview: text));
      return messageFromRow(row, chatIdParam, senderId);
    } catch (e) {
      debugPrint('ChatServiceSupabase sendMessage: $e');
      rethrow;
    }
  }

  /// Write a photo or document message whose file is already stored.
  ///
  /// [attachmentUrl] must be the private reference the files endpoint returned
  /// for THIS message (`chat-attachments/<chat>/<id>.<ext>`). A public storage
  /// URL is refused here, so no path in the app can put a chat file back on a
  /// public address — the database refuses it too (migration 118).
  static Future<Message> sendAttachmentMessage({
    required String chatIdParam,
    required String senderId,
    required String type,
    required String attachmentUrl,
    String caption = '',
    String? clientMessageId,
  }) async {
    if (type != 'image' && type != 'file') throw ChatServiceException('Type must be image or file');
    if (clientMessageId == null ||
        !ChatAttachments.isPrivateRefFor(attachmentUrl,
            chatId: chatIdParam, messageId: clientMessageId)) {
      throw ChatServiceException('Attachment is not stored for this message');
    }
    try {
      final content = attachmentContent(type, caption);
      final insert = {
        'chat_id': chatIdParam,
        'sender_id': senderId,
        'content': content,
        'type': type,
        'attachment_url': attachmentUrl,
      };
      final row = await _insertMessageRow(insert, clientMessageId: clientMessageId);
      debugPrint('[CHAT_NOTIFY][SEND] attachment type=$type chat_id=$chatIdParam sender_id=$senderId');
      await _client.from('chats').update({
        'last_message': previewFor(type: type, content: content),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatIdParam);
      unawaited(_notifyBackend(chatId: chatIdParam, senderId: senderId, preview: content));
      return messageFromRow(row, chatIdParam, senderId);
    } catch (e) {
      debugPrint('ChatServiceSupabase sendAttachmentMessage: $e');
      rethrow;
    }
  }

  /// Send a place (static pin). [label] is the user's human name for the spot
  /// ("Black gate next to the kiosk"); it becomes the message content so chat
  /// previews and reply quotes read naturally. Falls back to 'Location'.
  static Future<Message> sendLocation({
    required String chatId,
    required String senderId,
    required double latitude,
    required double longitude,
    String? label,
    String? clientMessageId,
  }) async {
    final content = (label != null && label.trim().isNotEmpty) ? label.trim() : 'Location';
    try {
      final insert = {
        'chat_id': chatId,
        'sender_id': senderId,
        'content': content,
        'type': 'location',
        'latitude': latitude,
        'longitude': longitude,
      };
      final row = await _insertMessageRow(insert, clientMessageId: clientMessageId);
      debugPrint('ChatServiceSupabase sendLocation: inserted chat_message id=${row['id']} chat_id=$chatId sender_id=$senderId');
      await _client.from('chats').update({
        'last_message': previewFor(type: 'location', content: content),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatId);
      // Fire-and-forget push to recipient (NestJS — same path as text/attachments).
      unawaited(_notifyBackend(chatId: chatId, senderId: senderId, preview: '📍 $content'));
      return messageFromRow(row, chatId, senderId);
    } catch (e) {
      debugPrint('ChatServiceSupabase sendLocation: $e');
      rethrow;
    }
  }

  /// Start live location sharing. [content] is the human-readable intent shown
  /// in previews and as the card title: 'On my way' for journeys (default) —
  /// legacy rows carry 'Live location'.
  static Future<Message> sendLiveLocation({
    required String chatId,
    required String senderId,
    required double latitude,
    required double longitude,
    required int durationMinutes,
    String content = 'On my way',
  }) async {
    // UTC: timestamptz round-trips a naive-local string as UTC (+offset).
    final liveUntil = DateTime.now().toUtc().add(Duration(minutes: durationMinutes));
    try {
      final insert = {
        'chat_id': chatId,
        'sender_id': senderId,
        'content': content,
        'type': 'live_location',
        'latitude': latitude,
        'longitude': longitude,
        'live_until': liveUntil.toIso8601String(),
      };
      final res = await _client.from('chat_messages').insert(insert).select().single();
      final row = res as Map<String, dynamic>;
      debugPrint('ChatServiceSupabase sendLiveLocation: inserted chat_message id=${row['id']} chat_id=$chatId sender_id=$senderId');
      await _client.from('chats').update({
        'last_message': '🚗 $content',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatId);
      // Fire-and-forget push to recipient (NestJS — same path as text/attachments).
      unawaited(_notifyBackend(chatId: chatId, senderId: senderId, preview: '🚗 $content'));
      return messageFromRow(row, chatId, senderId);
    } catch (e) {
      debugPrint('ChatServiceSupabase sendLiveLocation: $e');
      rethrow;
    }
  }

  /// Ask the other participant for their location. Renders as a Request Card
  /// with an inline "Share now" action on the recipient side. No coordinates
  /// are attached — this is a prompt, not a share.
  static Future<Message> sendLocationRequest({
    required String chatId,
    required String senderId,
    String? clientMessageId,
  }) async {
    try {
      final insert = {
        'chat_id': chatId,
        'sender_id': senderId,
        'content': 'Location requested',
        'type': 'location_request',
      };
      final row = await _insertMessageRow(insert, clientMessageId: clientMessageId);
      debugPrint('ChatServiceSupabase sendLocationRequest: inserted chat_message id=${row['id']} chat_id=$chatId');
      await _client.from('chats').update({
        'last_message': previewFor(type: 'location_request', content: 'Location requested'),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', chatId);
      unawaited(_notifyBackend(chatId: chatId, senderId: senderId, preview: '📍 Location requested'));
      return messageFromRow(row, chatId, senderId);
    } catch (e) {
      debugPrint('ChatServiceSupabase sendLocationRequest: $e');
      rethrow;
    }
  }

  /// End a journey as ARRIVED: closes the live window and stamps the message
  /// so both sides render the "Arrived" state (content is the render flag —
  /// same row-update RLS path as stopLiveLocation/updateMessageLocation).
  static Future<void> markJourneyArrived(String messageId) async {
    try {
      await _client.from('chat_messages').update({
        'content': 'Arrived',
        // UTC: live_until is timestamptz; a naive-local string round-trips as
        // UTC and displays +offset (the arrival receipt showed +3h in EAT).
        'live_until': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', messageId);
    } catch (e) {
      debugPrint('ChatServiceSupabase markJourneyArrived: $e');
      rethrow;
    }
  }

  /// Push the traveller's current position onto the live journey row.
  ///
  /// Best-effort by design and therefore NEVER throws: this is a periodic beat
  /// (every 8s) fired from a stream listener that cannot await it, so a rethrow
  /// surfaced as an unhandled async exception on every transient network blip —
  /// observed in the field as repeated
  /// `ClientException: SSLV3_ALERT_BAD_RECORD_MAC` crashing out of the journey
  /// loop. A dropped beat is harmless: the next one carries a fresher position
  /// and supersedes it. Returns false so a caller can react if it wants to.
  static Future<bool> updateMessageLocation({
    required String messageId,
    required double latitude,
    required double longitude,
  }) async {
    try {
      await _client.from('chat_messages').update({
        'latitude': latitude,
        'longitude': longitude,
      }).eq('id', messageId);
      return true;
    } catch (e) {
      debugPrint('ChatServiceSupabase updateMessageLocation (beat dropped): $e');
      return false;
    }
  }

  /// End live location (set live_until to now or clear).
  static Future<void> stopLiveLocation(String messageId) async {
    try {
      await _client.from('chat_messages').update({
        // UTC: timestamptz round-trips a naive-local string as UTC (+offset).
        'live_until': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', messageId);
    } catch (e) {
      debugPrint('ChatServiceSupabase stopLiveLocation: $e');
      rethrow;
    }
  }

  /// The conversation preview that stands in for a deleted last message — the
  /// same words the bubble shows (chat_bubbles.dart).
  static const String deletedPreview = 'This message was deleted';

  /// When [messageId] is [chatId]'s newest message, replace the preview the
  /// conversation list reads (`chats.last_message`, written on every send)
  /// with [deletedPreview].
  ///
  /// Found on device 2026-10-29: a message deleted for everyone still showed
  /// its text in BOTH people's conversation lists, because only the message
  /// row changed. Best effort — the delete itself has already succeeded, and
  /// the next send overwrites the preview anyway.
  static Future<void> _retirePreviewIfLatest(String chatId, String messageId) async {
    try {
      final latest = await _client
          .from('chat_messages')
          .select('id')
          .eq('chat_id', chatId)
          .order('created_at', ascending: false)
          .limit(1);
      final rows = latest as List;
      if (rows.isEmpty || (rows.first as Map)['id'] != messageId) return;
      await _client.from('chats').update({'last_message': deletedPreview}).eq('id', chatId);
    } catch (e) {
      debugPrint('ChatServiceSupabase deleteMessageForEveryone preview: $e');
    }
  }

  /// Soft-delete a message for everyone. The outcome distinguishes the
  /// 15-minute sender window from a server/RLS failure so the UI never blames
  /// the window for a fresh message that failed for another reason.
  static Future<DeleteForEveryoneResult> deleteMessageForEveryone(
    String messageId,
    DateTime messageTimestamp,
  ) async {
    if (DateTime.now().difference(messageTimestamp).inMinutes > 15) {
      return DeleteForEveryoneResult.windowExpired;
    }
    try {
      // .select() after .update() returns the rows that were actually mutated.
      // An empty list means 0 rows updated — RLS blocked the write silently.
      final rows = await _client.from('chat_messages').update({
        'deleted_for_everyone': true,
        'deleted_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', messageId).select();
      if ((rows as List).isEmpty) {
        debugPrint('ChatServiceSupabase deleteMessageForEveryone: 0 rows updated (RLS?)');
        return DeleteForEveryoneResult.failed;
      }
      final chatId = (rows.first as Map)['chat_id'] as String?;
      if (chatId != null) await _retirePreviewIfLatest(chatId, messageId);
      return DeleteForEveryoneResult.success;
    } catch (e) {
      debugPrint('ChatServiceSupabase deleteMessageForEveryone: $e');
      return DeleteForEveryoneResult.failed;
    }
  }

  /// The other participant of a chat being created: their profile when it can
  /// be read, else whatever this phone already knows about them, else an
  /// empty (unknown) name — never a stand-in that could be stored as a name.
  static Future<({String name, String avatarUrl})> _getUserProfile(
    String userId, {
    required String currentUserId,
  }) async {
    if (userId.isEmpty) return (name: '', avatarUrl: '');
    try {
      final profiles = await fetchProfiles([userId]);
      final person = profiles[userId];
      if (person != null) {
        unawaited(ChatStore.instance.upsertPeople(currentUserId, [person]));
        return (name: person.name ?? '', avatarUrl: person.avatarUrl ?? '');
      }
    } catch (e) {
      debugPrint('ChatServiceSupabase _getUserProfile: $e');
    }
    final known = await ChatStore.instance.person(currentUserId, userId);
    return (name: known?.name ?? '', avatarUrl: known?.avatarUrl ?? '');
  }

  /// Fire-and-forget: tell the backend to push a notification to the
  /// recipient of this chat message. Non-blocking — errors are logged only.
  static Future<void> _notifyBackend({
    required String chatId,
    required String senderId,
    required String preview,
  }) async {
    try {
      debugPrint('[CHAT_NOTIFY][GROUPED] posting to backend chatId=$chatId');
      final response = await api.post(
        Uri.parse(ApiConfig.chatNotify),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'chatId':          chatId,
          'senderId':        senderId,
          'messagePreview':  preview.length > 100 ? '${preview.substring(0, 100)}…' : preview,
        }),
      ).timeout(const Duration(seconds: 8));
      debugPrint('[CHAT_NOTIFY][UPDATE_EXISTING] backend status=${response.statusCode}');
    } catch (e) {
      // Never let notification failure affect the message send.
      debugPrint('[CHAT_NOTIFY][ERROR] $e');
    }
  }
}

class ChatServiceException implements Exception {
  final String message;
  ChatServiceException(this.message);
  @override
  String toString() => 'ChatServiceException: $message';
}