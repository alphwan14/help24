// ─────────────────────────────────────────────────────────────────────────────
// What the buttons on a chat notification do: Reply, Mark as read, Mute.
//
// They run wherever Android delivers the tap, usually a background isolate
// with no app and no widget tree. Reply and Mark as read go through the
// NestJS API (CLAUDE.md, "Data access": nothing new talks to Supabase from the
// app), signed with the Firebase ID token like every other API call:
//
//   Mark as read  POST /notifications/chat-read: the reader's incoming
//                 messages become seen and their unread count 0, exactly what
//                 opening the chat writes.
//   Reply         POST /notifications/chat-reply: one text message as the
//                 reader, the chat's preview, the other person's push, and the
//                 chat read, as in WhatsApp. The id is made here, so a retried
//                 reply is the same message.
//   Mute          ChatLocalPrefs: the device-local mute the chat menu sets.
// ─────────────────────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config/api_config.dart';
import 'chat_local_prefs.dart';
import 'delivery_receipts.dart';

/// The signed-in Firebase user and a fresh ID token.
typedef ApiIdentity = ({String uid, String idToken});

class ChatNotificationActions {
  ChatNotificationActions._();

  static const String reply = 'h24_reply';
  static const String read = 'h24_read';
  static const String mute = 'h24_mute';

  static bool isChatAction(String? id) => id == reply || id == read || id == mute;

  /// Mark [chatId] read. True when the server stamped it.
  static Future<bool> markRead(
    String chatId, {
    ApiIdentity? identity,
    http.Client? client,
  }) =>
      _post(
        ApiConfig.chatRead,
        (who) => {'chatId': chatId, 'userId': who.uid},
        identity: identity,
        client: client,
        what: 'mark read',
      );

  /// Send [text] to [chatId] from the notification. True when the message
  /// was stored; the server pushes it and reads the chat.
  static Future<bool> sendReply(
    String chatId,
    String text, {
    ApiIdentity? identity,
    http.Client? client,
    String? messageId,
  }) {
    final body = text.trim();
    if (body.isEmpty) return Future.value(false);
    final id = messageId ?? const Uuid().v4();
    return _post(
      ApiConfig.chatReply,
      (who) => {'chatId': chatId, 'senderId': who.uid, 'content': body, 'messageId': id},
      identity: identity,
      client: client,
      what: 'reply',
    );
  }

  static Future<bool> _post(
    String url,
    Map<String, String> Function(ApiIdentity who) body, {
    required String what,
    ApiIdentity? identity,
    http.Client? client,
  }) async {
    final c = client ?? http.Client();
    try {
      final who = identity ?? await DeliveryReceipts.firebaseIdentity();
      if (who == null) return false;
      final res = await c
          .post(
            Uri.parse(url),
            headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer ${who.idToken}'},
            body: jsonEncode(body(who)),
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode >= 300) {
        debugPrint('[CHAT_NOTIFY][ACTION] $what refused ${res.statusCode}');
        return false;
      }
      return true;
    } catch (e) {
      debugPrint('[CHAT_NOTIFY][ACTION] $what failed: $e');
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
