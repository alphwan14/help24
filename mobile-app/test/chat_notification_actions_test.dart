import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:help24/config/api_config.dart';
import 'package:help24/services/chat_notification_actions.dart';
import 'package:help24/services/notification_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

void main() {
  const chat = 'chat-1';
  const session = (uid: 'me', jwt: 'jwt-1');
  const identity = (uid: 'me', idToken: 'firebase-token');

  test('mark as read stamps only the other person\'s unseen messages', () {
    final q = ChatNotificationActions.seenUri(chat, 'me').queryParameters;
    expect(q['chat_id'], 'eq.chat-1');
    expect(q['sender_id'], 'neq.me', reason: 'never the reader\'s own messages');
    expect(q['status'], 'neq.seen', reason: 'a message already seen keeps its stamp');
  });

  test('mark as read writes seen with a time, then clears the unread count', () async {
    final calls = <http.Request>[];
    final client = MockClient((r) async {
      calls.add(r);
      if (r.method == 'GET') return http.Response(jsonEncode([{'user1': 'other', 'user2': 'me'}]), 200);
      return http.Response('', 204);
    });
    final ok = await ChatNotificationActions.markRead(chat, session: session, client: client, now: DateTime.utc(2026, 12, 4, 10));
    expect(ok, isTrue);
    final seen = jsonDecode(calls.first.body) as Map;
    expect(seen['status'], 'seen');
    expect(seen['seen_at'], '2026-12-04T10:00:00.000Z');
    expect(calls.first.headers['Authorization'], 'Bearer jwt-1');
    expect(jsonDecode(calls.last.body), {'user2_unread_count': 0});
  });

  test('a reply is stored as the reader, pushed to the other person, and reads the chat', () async {
    final calls = <http.Request>[];
    final client = MockClient((r) async {
      calls.add(r);
      if (r.method == 'GET') return http.Response(jsonEncode([{'user1': 'me', 'user2': 'other'}]), 200);
      return http.Response('', r.method == 'POST' ? 201 : 204);
    });
    final ok = await ChatNotificationActions.sendReply(chat, '  On my way  ',
        session: session, identity: identity, client: client, messageId: 'msg-1');
    expect(ok, isTrue);
    final insert = calls.firstWhere((r) => r.url.path.endsWith('/chat_messages') && r.method == 'POST');
    expect(jsonDecode(insert.body), {'id': 'msg-1', 'chat_id': chat, 'sender_id': 'me', 'content': 'On my way', 'type': 'text'});
    final push = calls.firstWhere((r) => r.url.toString() == ApiConfig.chatNotify);
    expect(push.headers['Authorization'], 'Bearer firebase-token', reason: 'the backend checks senderId against the Firebase uid');
    expect((jsonDecode(push.body) as Map)['senderId'], 'me');
    expect(calls.any((r) => r.method == 'PATCH' && r.url.queryParameters['status'] == 'neq.seen'), isTrue,
        reason: 'replying reads the chat, as in WhatsApp');
  });

  test('a refused reply says so, so the notification can show it was not sent', () async {
    final client = MockClient((r) async => http.Response('{"message":"denied"}', 403));
    final ok = await ChatNotificationActions.sendReply(chat, 'hello', session: session, identity: identity, client: client);
    expect(ok, isFalse);
  });

  test('an empty reply sends nothing', () async {
    var called = false;
    final client = MockClient((r) async {
      called = true;
      return http.Response('', 201);
    });
    expect(await ChatNotificationActions.sendReply(chat, '   ', session: session, identity: identity, client: client), isFalse);
    expect(called, isFalse);
  });

  test('only Help24\'s own buttons are handled as chat actions', () {
    expect(ChatNotificationActions.isChatAction('h24_reply'), isTrue);
    expect(ChatNotificationActions.isChatAction('h24_read'), isTrue);
    expect(ChatNotificationActions.isChatAction('h24_mute'), isTrue);
    expect(ChatNotificationActions.isChatAction(null), isFalse, reason: 'a plain tap still opens the chat');
  });

  test('the buttons appear only on builds whose manifest has their receiver', () {
    expect(chatActionsSupportedFor('14'), isFalse, reason: '1.0.13+14 and its patches: buttons would do nothing');
    expect(chatActionsSupportedFor('15'), isTrue);
    expect(chatActionsSupportedFor('16'), isTrue);
    expect(chatActionsSupportedFor(''), isFalse);
  });

  test('a sender photo becomes a round avatar, a JPEG (no alpha) included', () {
    // The phone's RangeError came from a 3-channel JPEG: decode one, as the app does.
    final jpeg = img.decodeJpg(img.encodeJpg(img.Image(width: 300, height: 200)..clear(img.ColorRgb8(200, 50, 50))))!;
    expect(jpeg.numChannels, 3);
    final round = roundAvatar(jpeg);
    expect([round.width, round.height], [192, 192]);
    expect(round.getPixel(0, 0).a, 0, reason: 'corners are transparent');
    expect(round.getPixel(96, 96).a, 255, reason: 'the middle is the photo');
    expect(round.getPixel(96, 96).r, greaterThan(150));
  });

  test('the bundle summary counts messages and chats in plain words', () {
    expect(summaryLine(total: 1, chats: 1), '1 new message');
    expect(summaryLine(total: 3, chats: 1), '3 new messages');
    expect(summaryLine(total: 5, chats: 2), '5 messages from 2 chats');
  });
}
