// ─────────────────────────────────────────────────────────────────────────────
// What the buttons on a chat notification do: Reply, Mark as read, Mute.
//
// They run wherever Android delivers the tap, usually a background isolate
// with no app, no Supabase client and no signed-in widget tree. So everything
// here talks REST with a [DeliveryReceipts.backgroundSession] token, the same
// way the push handler acknowledges delivery, and writes exactly what the app
// writes when the person does the same thing in the chat screen:
//
//   Mark as read  ChatServiceSupabase.markMessagesSeen: incoming messages to
//                 status 'seen' with seen_at, and this user's unread count to 0.
//   Reply         ChatServiceSupabase.sendMessage: one text row, the chat's
//                 last_message, then POST /notifications/chat-message so the
//                 other person gets their push. Replying also reads the chat,
//                 as it does in WhatsApp.
//   Mute          ChatLocalPrefs: the device-local mute the chat menu sets.
// ─────────────────────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config/api_config.dart';
import '../config/supabase_config.dart';
import 'chat_local_prefs.dart';
import 'chat_service_supabase.dart' show ChatServiceSupabase;
import 'delivery_receipts.dart';

class ChatNotificationActions {
  ChatNotificationActions._();

  static const String reply = 'h24_reply';
  static const String read = 'h24_read';
  static const String mute = 'h24_mute';

  static bool isChatAction(String? id) => id == reply || id == read || id == mute;

  /// The PATCH that marks [uid]'s incoming messages in [chatId] read. Never
  /// touches the user's own messages; already-seen rows keep their stamp.
  @visibleForTesting
  static Uri seenUri(String chatId, String uid) => Uri.parse(
        '${SupabaseConfig.supabaseUrl}/rest/v1/chat_messages'
        '?chat_id=eq.${Uri.encodeQueryComponent(chatId)}'
        '&sender_id=neq.${Uri.encodeQueryComponent(uid)}'
        '&status=neq.seen',
      );

  /// Mark [chatId] read. True when the messages were stamped.
  static Future<bool> markRead(
    String chatId, {
    BackgroundSession? session,
    http.Client? client,
    DateTime? now,
  }) async {
    final c = client ?? http.Client();
    try {
      final s = session ?? await DeliveryReceipts.backgroundSession(client: c);
      if (s == null) return false;
      final headers = DeliveryReceipts.headersFor(s.jwt);
      final res = await c
          .patch(
            seenUri(chatId, s.uid),
            headers: {...headers, 'Prefer': 'return=minimal'},
            body: jsonEncode({'status': 'seen', 'seen_at': (now ?? DateTime.now()).toUtc().toIso8601String()}),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode >= 300) {
        debugPrint('[CHAT_NOTIFY][ACTION] mark read refused ${res.statusCode}');
        return false;
      }
      // The unread badge, as markMessagesSeen resets it. Best effort.
      try {
        final row = await c
            .get(
              Uri.parse('${SupabaseConfig.supabaseUrl}/rest/v1/chats'
                  '?id=eq.${Uri.encodeQueryComponent(chatId)}&select=user1,user2'),
              headers: headers,
            )
            .timeout(const Duration(seconds: 8));
        final rows = jsonDecode(row.body);
        if (rows is List && rows.isNotEmpty) {
          final col = rows.first['user1'] == s.uid ? 'user1_unread_count' : 'user2_unread_count';
          await c
              .patch(
                Uri.parse('${SupabaseConfig.supabaseUrl}/rest/v1/chats?id=eq.${Uri.encodeQueryComponent(chatId)}'),
                headers: {...headers, 'Prefer': 'return=minimal'},
                body: jsonEncode({col: 0}),
              )
              .timeout(const Duration(seconds: 8));
        }
      } catch (_) {}
      return true;
    } catch (e) {
      debugPrint('[CHAT_NOTIFY][ACTION] mark read failed: $e');
      return false;
    } finally {
      if (client == null) c.close();
    }
  }

  /// Send [text] to [chatId] from the notification. True when the message was
  /// stored; the other person's push and the read stamp are best effort after.
  static Future<bool> sendReply(
    String chatId,
    String text, {
    BackgroundSession? session,
    ({String uid, String idToken})? identity,
    http.Client? client,
    String? messageId,
  }) async {
    final body = text.trim();
    if (body.isEmpty) return false;
    final c = client ?? http.Client();
    try {
      final who = identity ?? await DeliveryReceipts.firebaseIdentity();
      if (who == null) return false;
      final s = session ?? await DeliveryReceipts.backgroundSession(client: c, identity: () async => who);
      if (s == null) return false;
      final headers = DeliveryReceipts.headersFor(s.jwt);
      // A client id makes a retried insert the same message, as the outbox does.
      final id = messageId ?? const Uuid().v4();
      final insert = await c
          .post(
            Uri.parse('${SupabaseConfig.supabaseUrl}/rest/v1/chat_messages'),
            headers: {...headers, 'Prefer': 'return=minimal'},
            body: jsonEncode({'id': id, 'chat_id': chatId, 'sender_id': s.uid, 'content': body, 'type': 'text'}),
          )
          .timeout(const Duration(seconds: 10));
      if (insert.statusCode >= 300 && insert.statusCode != 409) {
        debugPrint('[CHAT_NOTIFY][ACTION] reply refused ${insert.statusCode}');
        return false;
      }
      try {
        await c
            .patch(
              Uri.parse('${SupabaseConfig.supabaseUrl}/rest/v1/chats?id=eq.${Uri.encodeQueryComponent(chatId)}'),
              headers: {...headers, 'Prefer': 'return=minimal'},
              body: jsonEncode({
                'last_message': ChatServiceSupabase.previewFor(type: 'text', content: body),
                'updated_at': DateTime.now().toUtc().toIso8601String(),
              }),
            )
            .timeout(const Duration(seconds: 8));
      } catch (_) {}
      try {
        await c
            .post(
              Uri.parse(ApiConfig.chatNotify),
              headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer ${who.idToken}'},
              body: jsonEncode({
                'chatId': chatId,
                'senderId': s.uid,
                'messagePreview': body.length > 100 ? '${body.substring(0, 100)}…' : body,
              }),
            )
            .timeout(const Duration(seconds: 8));
      } catch (e) {
        debugPrint('[CHAT_NOTIFY][ACTION] reply push failed: $e');
      }
      await markRead(chatId, session: s, client: c);
      return true;
    } catch (e) {
      debugPrint('[CHAT_NOTIFY][ACTION] reply failed: $e');
      return false;
    } finally {
      if (client == null) c.close();
    }
  }

  /// Mute [chatId] on this phone. Never un-mutes.
  static Future<void> muteChat(String chatId) async {
    if (!await ChatLocalPrefs.isMuted(chatId)) await ChatLocalPrefs.toggleMuted(chatId);
  }
}
