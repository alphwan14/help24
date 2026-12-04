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
  const identity = (uid: 'me', idToken: 'firebase-token');

  test('mark as read is one signed API call, never a direct Supabase write', () async {
    final calls = <http.Request>[];
    final client = MockClient((r) async {
      calls.add(r);
      return http.Response('{"ok":true}', 200);
    });
    expect(await ChatNotificationActions.markRead(chat, identity: identity, client: client), isTrue);
    expect(calls, hasLength(1));
    expect(calls.single.url.toString(), ApiConfig.chatRead);
    expect(calls.single.headers['Authorization'], 'Bearer firebase-token',
        reason: 'the API binds userId to the uid in the token');
    expect(jsonDecode(calls.single.body), {'chatId': chat, 'userId': 'me'});
    expect(calls.single.url.path.contains('/rest/v1/'), isFalse);
  });

  test('a reply is one signed API call carrying its own id, so a retry is the same message', () async {
    final calls = <http.Request>[];
    final client = MockClient((r) async {
      calls.add(r);
      return http.Response('{"ok":true}', 200);
    });
    final ok = await ChatNotificationActions.sendReply(chat, '  On my way  ',
        identity: identity, client: client, messageId: 'msg-1');
    expect(ok, isTrue);
    expect(calls.single.url.toString(), ApiConfig.chatReply);
    expect(calls.single.headers['Authorization'], 'Bearer firebase-token');
    expect(jsonDecode(calls.single.body), {'chatId': chat, 'senderId': 'me', 'content': 'On my way', 'messageId': 'msg-1'});
  });

  test('a refused reply says so, so the notification can show it was not sent', () async {
    final client = MockClient((r) async => http.Response('{"message":"You cannot send messages right now"}', 403));
    expect(await ChatNotificationActions.sendReply(chat, 'hello', identity: identity, client: client), isFalse);
  });

  test('an empty reply sends nothing', () async {
    var called = false;
    final client = MockClient((r) async {
      called = true;
      return http.Response('', 201);
    });
    expect(await ChatNotificationActions.sendReply(chat, '   ', identity: identity, client: client), isFalse);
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
