import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' show DartPluginRegistrant;
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart' show openAppSettings;
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_firebase.dart';
import 'auth_service.dart';
import 'chat_local_prefs.dart';
import 'chat_notification_actions.dart';
import 'chat_push_ingest.dart';
import 'chat_sync.dart';
import 'delivery_receipts.dart';
import 'notification_capability.dart';
import '../theme/app_theme.dart';
import 'user_profile_service.dart';
import '../utils/photo_urls.dart';

export 'notification_capability.dart' show NotificationCapability;

// ── Channel constants ─────────────────────────────────────────────────────────
// Must match:
//   AndroidManifest.xml → com.google.firebase.messaging.default_notification_channel_id
//   MainActivity.kt     → NotificationChannel id
//   Backend             → android.notification.channelId
/// The status-bar icon: the Help24 mark as a white silhouette
/// (res/drawable-*/ic_stat_help24.png), which Android tints with [_kAccent].
/// It used to be the launcher tile, which Android draws as a boxed blob.
/// Ships in the 1.0.12 APK: a patch for an older release must not name it.
const String _kSmallIcon = '@drawable/ic_stat_help24';
const Color _kAccent = AppTheme.brandAmber;

const String _kChannelId   = 'help24_high_importance';
const String _kChannelName = 'Help24 Notifications';
const String _kChannelDesc = 'Job updates, payments, and messages';

// ── Persistent chat notification cache ───────────────────────────────────────
// SharedPreferences-backed so the cache survives process kills and is readable
// by both the main isolate (foreground) and the background handler isolate.
// Key: 'help24_cn_<chatId>'  Value: JSON array of {sn, t, ts}
const String _kCachePrefix = 'help24_cn_';
const int    _kMaxCachedMessages = 10;

/// Every chat notification is in ONE group with a summary, so several chats
/// bundle under Help24 the way WhatsApp's do: the bundle lists the chats, and
/// each chat expands to its unread messages in order. Each chat used to be its
/// own group, so two chats were two loose cards with nothing tying them.
const String _kChatGroupKey  = 'help24_chats';
const int    _kChatSummaryId = 0x48323424;

/// One notification per chat, replaced as messages arrive.
int _chatNotifId(String chatId) => chatId.hashCode.abs() & 0x7FFFFFFF;

/// Reply, Mark as read, Mute: what WhatsApp offers on a message, handled by
/// [ChatNotificationActions] without opening the app.
const List<AndroidNotificationAction> _chatActions = [
  AndroidNotificationAction(
    ChatNotificationActions.reply,
    'Reply',
    inputs: [AndroidNotificationActionInput(label: 'Message')],
    // No Android "smart replies": in a marketplace a one-tap "Paid" or "Done"
    // would read as a fact to the other person.
    allowGeneratedReplies: false,
    // The notification is updated (cleared, or "Not sent") once the reply
    // has gone; cancelling now would hide a failure.
    cancelNotification: false,
  ),
  AndroidNotificationAction(ChatNotificationActions.read, 'Mark as read'),
  AndroidNotificationAction(ChatNotificationActions.mute, 'Mute'),
];

/// The first build whose manifest declares the receiver the buttons need
/// (AndroidManifest.xml). A patch on an older release keeps that release's
/// manifest, so buttons there would look right and do nothing.
const int _kFirstBuildWithChatActions = 15;

bool? _actionsSupported;

@visibleForTesting
bool chatActionsSupportedFor(String buildNumber) =>
    (int.tryParse(buildNumber) ?? 0) >= _kFirstBuildWithChatActions;

/// Device testing only: a build of the current version with the receiver in
/// its manifest (flutter build ... --dart-define=H24_CHAT_ACTIONS=true).
const bool _kForceChatActions = bool.fromEnvironment('H24_CHAT_ACTIONS');

Future<bool> _chatActionsSupported() async {
  if (_kForceChatActions) return true;
  final known = _actionsSupported;
  if (known != null) return known;
  try {
    return _actionsSupported = chatActionsSupportedFor((await PackageInfo.fromPlatform()).buildNumber);
  } catch (_) {
    return false;
  }
}

/// How many unread messages each chat notification holds, by notification id.
/// Android does not hand a notification's payload back, so the summary's
/// count is kept here beside the thread cache.
const String _kCountsKey = 'help24_cn_counts';

Future<Map<String, int>> _loadCounts(SharedPreferences prefs) async {
  try {
    final raw = prefs.getString(_kCountsKey);
    if (raw == null) return {};
    return (jsonDecode(raw) as Map).map((k, v) => MapEntry(k as String, (v as num).toInt()));
  } catch (_) {
    return {};
  }
}

Future<void> _setCount(int notifId, int? count) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final counts = await _loadCounts(prefs);
    if (count == null) {
      counts.remove('$notifId');
    } else {
      counts['$notifId'] = count;
    }
    await prefs.setString(_kCountsKey, jsonEncode(counts));
  } catch (_) {}
}

class _CachedMsg {
  final String senderName;
  final String text;
  final DateTime timestamp;
  _CachedMsg({required this.senderName, required this.text, required this.timestamp});
}

Future<List<_CachedMsg>> _loadCache(String chatId) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    // reload() forces a disk re-read, bypassing the in-memory cache.
    // Without this, the main isolate never sees writes made by the
    // background handler isolate (they write to the same XML file but
    // each isolate holds its own in-memory snapshot).
    await prefs.reload();
    final raw   = prefs.getString('$_kCachePrefix$chatId');
    if (raw == null) return [];
    final list  = jsonDecode(raw) as List;
    return list.map<_CachedMsg>((m) => _CachedMsg(
      senderName: (m['sn'] as String?) ?? '',
      text:       (m['t']  as String?) ?? '',
      timestamp:  DateTime.fromMillisecondsSinceEpoch((m['ts'] as int?) ?? 0),
    )).toList();
  } catch (_) {
    return [];
  }
}

Future<void> _saveCache(String chatId, List<_CachedMsg> msgs) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final json  = jsonEncode(msgs.map((m) => {
      'sn': m.senderName,
      't':  m.text,
      'ts': m.timestamp.millisecondsSinceEpoch,
    }).toList());
    await prefs.setString('$_kCachePrefix$chatId', json);
  } catch (_) {}
}

/// Parse the backend-supplied `thread` payload (JSON array of {s,t,ts}).
/// This is the AUTHORITATIVE thread source — the backend builds it from the DB
/// on every push, so MessagingStyle renders deterministically regardless of
/// whether the cross-isolate SharedPreferences cache persisted.
List<_CachedMsg> _parseThread(String raw) {
  try {
    final list = jsonDecode(raw) as List;
    return list.map<_CachedMsg>((m) => _CachedMsg(
      senderName: (m['s'] as String?) ?? 'Someone',
      text:       (m['t'] as String?) ?? '',
      timestamp:  DateTime.fromMillisecondsSinceEpoch((m['ts'] as int?) ?? 0),
    )).toList();
  } catch (_) {
    return [];
  }
}

// ── Module-level singletons ───────────────────────────────────────────────────
final FlutterLocalNotificationsPlugin _localNotifications =
    FlutterLocalNotificationsPlugin();

const AndroidNotificationChannel _androidChannel = AndroidNotificationChannel(
  _kChannelId,
  _kChannelName,
  description: _kChannelDesc,
  importance: Importance.max,
  playSound: true,
  enableVibration: true,
);

// ── Background handler ────────────────────────────────────────────────────────
// Called by FCM when the app is backgrounded/terminated AND the message is
// data-only (no `notification` field).  Chat messages are sent data-only from
// the backend so we can build MessagingStyle here instead of getting the plain
// replacement behaviour that FCM auto-display with `android.notification.tag`
// would produce.
//
// This runs in a SEPARATE Dart isolate — no access to main-isolate globals.
// SharedPreferences provides the cross-isolate persistent cache.
@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  final type    = message.data['type']    as String? ?? '';
  final chatId  = message.data['chat_id'] as String?;
  final emitter = message.data['emitter'] as String?;
  final hasNotif = message.notification != null;

  // Full lifecycle trace — identifies the EXACT push shape and origin.
  debugPrint('[FCM][REMOTE_RECEIVED] bg id=${message.messageId} type=$type '
      'emitter=$emitter hasNotification=$hasNotif');
  debugPrint('[FCM][FULL_PAYLOAD] ${message.data}');
  debugPrint('[FCM][HAS_NOTIFICATION] ${message.notification != null} '
      'title=${message.notification?.title} body=${message.notification?.body}');
  debugPrint('[FCM][EMITTER_FINGERPRINT] emitter=$emitter '
      'version=${message.data['emitter_version']} service=${message.data['emitter_service']}');
  debugPrint('[FCM][BACKGROUND_HANDLER] id=${message.messageId} type=$type chatId=$chatId');

  // A legitimate chat push is data-only (hasNotification=false) and stamped
  // emitter='nestjs'. Anything else is a FOREIGN emitter (legacy edge function,
  // stale webhook, DB trigger) — log it loudly so the duplicate source is named.
  if (type == 'chat_message' && emitter != 'nestjs') {
    debugPrint('[FCM][FOREIGN_EMITTER] chat push without emitter=nestjs '
        '(emitter=$emitter hasNotification=$hasNotif) - THIS is the duplicate source. '
        'title=${message.notification?.title} body=${message.notification?.body}');
  }
  if (hasNotif) {
    // Data-only chat pushes never carry a notification block. If one does, the
    // OS may also auto-display it → duplicate. Name it.
    debugPrint('[FCM][AUTO_NOTIFICATION_RISK] push carries a notification block '
        'title=${message.notification?.title} - OS may auto-display a second card');
  }

  if (type != 'chat_message' || chatId == null) return;

  // The message is on this phone now: tell the sender (their second tick).
  // Started first and awaited last, so it runs alongside the notification
  // rather than delaying it — and is finished before this isolate may be
  // torn down. A muted chat still acknowledges: muting hides the
  // notification, not the fact that the message arrived.
  //
  // The same session also stores the message in the chat database, so the
  // next launch — offline or not — shows what this push announced. One token
  // exchange serves both.
  final session = DeliveryReceipts.backgroundSession();
  final ack = DeliveryReceipts.acknowledgeFromPush(chatId, session: session);
  final stored = ChatPushIngest.ingest(chatId, session: session);

  // Muted chats: honor the device-local mute even when the app is killed —
  // possible because chat pushes are data-only (we render, not the OS).
  if (await ChatLocalPrefs.isMuted(chatId)) {
    debugPrint('[CHAT_NOTIFY][MUTED] chatId=$chatId - notification suppressed');
    await ack;
    await stored;
    return;
  }

  // flutter_local_notifications requires bindings + channel setup in every isolate.
  WidgetsFlutterBinding.ensureInitialized();
  await _localNotifications
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(_androidChannel);
  const androidInit = AndroidInitializationSettings(_kSmallIcon);
  await _localNotifications.initialize(
    const InitializationSettings(android: androidInit),
    onDidReceiveBackgroundNotificationResponse: notificationActionInBackground,
  );

  final senderName = message.data['sender_name']      as String? ?? 'Someone';
  final body       = message.data['message_preview']  as String? ?? '';
  final threadRaw  = message.data['thread']           as String?;

  // Prefer the backend-supplied thread (authoritative, DB-built). Fall back to
  // the local cross-isolate cache only when the payload omits it (older backend).
  List<_CachedMsg> cache;
  if (threadRaw != null && threadRaw.isNotEmpty) {
    cache = _parseThread(threadRaw);
    debugPrint('[CHAT_NOTIFY][THREAD_FROM_BACKEND] chatId=$chatId count=${cache.length}');
    // Mirror to local cache so foreground history stays consistent.
    await _saveCache(chatId, cache);
  } else {
    cache = await _loadCache(chatId);
    final isNewThread = cache.isEmpty;
    debugPrint('[CHAT_NOTIFY][${isNewThread ? 'THREAD_CREATED' : 'THREAD_FOUND'}] chatId=$chatId historyCount=${cache.length}');
    cache.add(_CachedMsg(senderName: senderName, text: body, timestamp: DateTime.now()));
    if (cache.length > _kMaxCachedMessages) cache.removeAt(0);
    await _saveCache(chatId, cache);
    debugPrint('[CHAT_NOTIFY][MESSAGE_APPENDED] chatId=$chatId totalCount=${cache.length}');
  }

  await _showMessagingStyleNotif(
    chatId: chatId,
    latestSender: senderName,
    latestBody:   body,
    cache:        cache,
    data:         Map<String, dynamic>.from(message.data),
  );
  debugPrint('[CHAT_NOTIFY][THREAD_REBUILT] chatId=$chatId totalMessages=${cache.length}');
  await ack;
  await stored;
}

// ── Shared notification builder ───────────────────────────────────────────────
// Used by both the foreground handler and the background handler so both paths
// produce identical MessagingStyle notifications.
Future<void> _showMessagingStyleNotif({
  required String chatId,
  required String latestSender,
  required String latestBody,
  required List<_CachedMsg> cache,
  required Map<String, dynamic> data,
}) async {
  final int    notifId  = _chatNotifId(chatId);
  const String groupKey = _kChatGroupKey;

  debugPrint('[CHAT_NOTIFY][THREAD_REUSED] chatId=$chatId notifId=$notifId groupKey=$groupKey');
  debugPrint('[CHAT_NOTIFY][THREAD_HISTORY_COUNT] chatId=$chatId count=${cache.length}');
  debugPrint('[CHAT_NOTIFY][APPEND_MESSAGE] chatId=$chatId sender=$latestSender preview=$latestBody');
  // The ONLY place chat notifications are rendered. If you ever see TWO cards but
  // only ONE [FCM][LOCAL_RENDER] per message, the second card is an OS auto-display
  // from a foreign emitter (push with a notification block), not this code.
  debugPrint('[FCM][LOCAL_RENDER] chatId=$chatId notifId=$notifId sender=$latestSender messages=${cache.length}');

  // The sender's photo, as WhatsApp shows it on each message and the card.
  final avatar = await _avatarFile(data['sender_avatar'] as String?);
  final avatarIcon = avatar == null ? null : BitmapFilePathAndroidIcon(avatar);

  try {
    final messages = cache.map((m) => Message(
      m.text,
      m.timestamp,
      // A null person is "you": a reply that did not go (see _showNotSent).
      m.senderName.isEmpty
          ? null
          : Person(name: m.senderName, key: m.senderName, icon: m.senderName == latestSender ? avatarIcon : null),
    )).toList();

    await _localNotifications.show(
      notifId,
      latestSender,
      latestBody,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _kChannelId,
          _kChannelName,
          channelDescription: _kChannelDesc,
          importance:      Importance.max,
          priority:        Priority.high,
          playSound:       true,
          enableVibration: true,
          icon: _kSmallIcon,
          color: _kAccent,
          groupKey:        groupKey,
          setAsGroupSummary: false,
          category: AndroidNotificationCategory.message,
          largeIcon: avatar == null ? null : FilePathAndroidBitmap(avatar),
          actions: await _chatActionsSupported() ? _chatActions : null,
          styleInformation: MessagingStyleInformation(
            const Person(name: 'You'),
            conversationTitle: latestSender,
            groupConversation: false,
            messages:          messages,
          ),
        ),
      ),
      payload: jsonEncode(data),
    );
    await _setCount(notifId, cache.where((m) => m.senderName.isNotEmpty).length);
    await _refreshChatSummary();
  } catch (e) {
    // MessagingStyle is unavailable (old device / missing dependency).
    // Show a plain notification rather than silently dropping it.
    // We log this so it's easy to spot during QA.
    debugPrint('[CHAT_NOTIFY][FALLBACK_BLOCKED] MessagingStyle failed - falling back to plain: $e');
    try {
      await _localNotifications.show(
        notifId, latestSender, latestBody,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _kChannelId, _kChannelName,
            channelDescription: _kChannelDesc,
            icon: _kSmallIcon,
            color: _kAccent,
            importance: Importance.max,
            priority:   Priority.high,
            playSound:       true,
            enableVibration: true,
          ),
        ),
        payload: jsonEncode(data),
      );
    } catch (_) {}
  }
}

/// The sender's photo as a small round PNG on disk, for the notification.
/// Through the photo CDN like every other avatar; null when there is none or
/// it cannot be fetched in a few seconds (the notification must not wait).
Future<String?> _avatarFile(String? url) async {
  final raw = url?.trim() ?? '';
  if (raw.isEmpty) return null;
  try {
    final shown = displayPhotoUrl(raw);
    final dir = Directory('${(await getTemporaryDirectory()).path}/notif_avatars');
    final file = File('${dir.path}/${shown.hashCode.toUnsigned(32)}.png');
    if (await file.exists() &&
        DateTime.now().difference(await file.lastModified()) < const Duration(days: 3)) {
      return file.path;
    }
    final res = await http.get(Uri.parse(shown)).timeout(const Duration(seconds: 4));
    if (res.statusCode != 200 || res.bodyBytes.isEmpty) return null;
    final decoded = img.decodeImage(res.bodyBytes);
    if (decoded == null) return null;
    final round = roundAvatar(decoded);
    await dir.create(recursive: true);
    await file.writeAsBytes(img.encodePng(round), flush: true);
    return file.path;
  } catch (e) {
    debugPrint('[CHAT_NOTIFY][AVATAR] none: $e');
    return null;
  }
}

/// [source] as a 192 px circle: a centred square crop with transparent
/// corners, like the avatars in the app and in WhatsApp's notifications.
/// Done by hand: the image package's own `radius` crop wrote past the pixel
/// buffer on the phone (a RangeError on every photo tried).
@visibleForTesting
img.Image roundAvatar(img.Image source, {int size = 192}) {
  final square = img.copyResizeCropSquare(source, size: size);
  final out = img.Image(width: size, height: size, numChannels: 4);
  final r = size / 2;
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      final dx = x + 0.5 - r, dy = y + 0.5 - r;
      // A one-pixel soft edge, so the circle is not jagged.
      final coverage = (r - math.sqrt(dx * dx + dy * dy) + 0.5).clamp(0.0, 1.0);
      if (coverage <= 0) continue;
      final p = square.getPixel(x, y);
      out.setPixelRgba(x, y, p.r, p.g, p.b, (255 * coverage).round());
    }
  }
  return out;
}

/// The bundle's summary: one line per chat and how many unread messages, or
/// nothing at all once no chat notification is left.
Future<void> _refreshChatSummary() async {
  try {
    final active = await _localNotifications.getActiveNotifications();
    final chats = active.where((n) => n.groupKey == _kChatGroupKey && n.id != _kChatSummaryId).toList();
    if (chats.isEmpty) {
      await _localNotifications.cancel(_kChatSummaryId);
      return;
    }
    final counts = await _loadCounts(await SharedPreferences.getInstance());
    var total = 0;
    final lines = <String>[];
    for (final n in chats) {
      final count = counts['${n.id}'] ?? 1;
      total += count < 1 ? 1 : count;
      lines.add('${n.title ?? 'Message'}: ${n.body ?? ''}');
    }
    final summary = summaryLine(total: total, chats: chats.length);
    await _localNotifications.show(
      _kChatSummaryId,
      'Help24',
      summary,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _kChannelId,
          _kChannelName,
          channelDescription: _kChannelDesc,
          icon: _kSmallIcon,
          color: _kAccent,
          importance: Importance.max,
          priority: Priority.high,
          groupKey: _kChatGroupKey,
          setAsGroupSummary: true,
          // The chat that arrived already rang; the summary stays quiet.
          groupAlertBehavior: GroupAlertBehavior.children,
          onlyAlertOnce: true,
          category: AndroidNotificationCategory.message,
          styleInformation: InboxStyleInformation(lines, contentTitle: 'Help24', summaryText: summary),
        ),
      ),
    );
  } catch (e) {
    debugPrint('[CHAT_NOTIFY][SUMMARY] $e');
  }
}

/// "3 new messages", "5 messages from 2 chats".
@visibleForTesting
String summaryLine({required int total, required int chats}) {
  final messages = '$total ${total == 1 ? 'message' : 'messages'}';
  return chats <= 1 ? '$total new ${total == 1 ? 'message' : 'messages'}' : '$messages from $chats chats';
}

/// Remove [chatId]'s notification and its remembered thread, then the summary.
Future<void> _clearChat(String chatId) async {
  try {
    await _localNotifications.cancel(_chatNotifId(chatId));
    await _setCount(_chatNotifId(chatId), null);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_kCachePrefix$chatId');
  } catch (_) {}
  await _refreshChatSummary();
}

/// A reply that could not be sent stays visible, in the thread, saying so.
Future<void> _showNotSent(Map<String, dynamic> data, String text) async {
  final chatId = data['chat_id'] as String? ?? '';
  final thread = await _loadCache(chatId);
  final sender = data['sender_name'] as String? ?? 'Someone';
  thread.add(_CachedMsg(senderName: '', text: 'Not sent: $text', timestamp: DateTime.now()));
  await _showMessagingStyleNotif(
    chatId: chatId,
    latestSender: sender,
    latestBody: 'Your reply was not sent. Open the chat to try again.',
    cache: thread,
    data: data,
  );
}

/// What a button on a chat notification does. Runs in whichever isolate
/// Android delivers the tap to.
Future<void> _handleChatAction(NotificationResponse response) async {
  Map<String, dynamic> data;
  try {
    data = jsonDecode(response.payload ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    return;
  }
  final chatId = data['chat_id'] as String?;
  if (chatId == null || chatId.isEmpty) return;
  debugPrint('[CHAT_NOTIFY][ACTION] ${response.actionId} chatId=$chatId');
  switch (response.actionId) {
    case ChatNotificationActions.read:
      await _clearChat(chatId);
      await ChatNotificationActions.markRead(chatId);
    case ChatNotificationActions.mute:
      await ChatNotificationActions.muteChat(chatId);
      await _clearChat(chatId);
    case ChatNotificationActions.reply:
      final text = response.input?.trim() ?? '';
      if (text.isEmpty) return;
      if (await ChatNotificationActions.sendReply(chatId, text)) {
        await _clearChat(chatId);
      } else {
        await _showNotSent(data, text);
      }
  }
}

/// Buttons on a chat notification pressed while the app is not running.
@pragma('vm:entry-point')
Future<void> notificationActionInBackground(NotificationResponse response) async {
  // A fresh isolate: plugins (prefs, http, the notifications plugin itself)
  // must be registered and initialised before any is used.
  DartPluginRegistrant.ensureInitialized();
  try {
    await _localNotifications.initialize(
      const InitializationSettings(android: AndroidInitializationSettings(_kSmallIcon)),
    );
  } catch (_) {}
  await _handleChatAction(response);
}

// ── NotificationService ───────────────────────────────────────────────────────

class NotificationService {
  static final FirebaseMessaging _messaging = FirebaseMessaging.instance;
  static String? _currentToken;
  static GlobalKey<NavigatorState>? _navigatorKey;
  static bool _tokenRefreshListenerAttached = false;
  // Idempotency guards — prevent double listener attachment after hot restart
  // or an accidental second initialize()/setupMessageHandlers() call, which
  // would make onMessage fire (and render) twice per push.
  static bool _initialized = false;
  static bool _handlersAttached = false;

  static void Function(Map<String, dynamic> data)? _onLocalTapCallback;

  /// Held so the launch-message check in [initialize] can route a tap through
  /// the same handler as a live one. See [_deliverLaunchMessage].
  static void Function(RemoteMessage message)? _onNotificationTapCallback;

  static String? get currentToken => _currentToken;

  static void setNavigatorKey(GlobalKey<NavigatorState>? key) {
    _navigatorKey = key;
  }

  static void setOnLocalNotificationTap(
      void Function(Map<String, dynamic> data) callback) {
    _onLocalTapCallback = callback;
  }

  // ── Initialisation ──────────────────────────────────────────────────────────

  static Future<void> initialize() async {
    if (!AppFirebase.isReady) {
      debugPrint('[FCM][INIT] Firebase not ready - skipping');
      return;
    }
    if (_initialized) {
      debugPrint('[FCM][INIT] already initialized - skipping (idempotency guard)');
      return;
    }
    _initialized = true;
    debugPrint('[FCM][INIT] starting');
    try {
      // Create notification channel (idempotent on Android).
      await _localNotifications
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(_androidChannel);
      debugPrint('[FCM][CHANNEL] created id=$_kChannelId');

      // Initialise flutter_local_notifications.
      const androidInit = AndroidInitializationSettings(_kSmallIcon);
      await _localNotifications.initialize(
        const InitializationSettings(android: androidInit),
        onDidReceiveNotificationResponse: _onLocalNotificationResponse,
        onDidReceiveBackgroundNotificationResponse: notificationActionInBackground,
      );
      // The callback above covers taps while the app runs; this covers the tap
      // that started it.
      await _deliverLocalLaunchTap();

      // iOS: suppress OS banner in foreground; in-app overlay handles display.
      await FirebaseMessaging.instance.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: true,
        sound: false,
      );

      // Background handler — must be registered early.
      FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

      await _requestPermissionAndToken();
      _attachTokenRefreshListener();
      // Firebase is ready here, so the launch-message check can finally run.
      await _deliverLaunchMessage();

      debugPrint('[FCM][INIT] complete');
    } catch (e, st) {
      debugPrint('[FCM][INIT][ERROR] $e');
      if (kDebugMode) debugPrint(st.toString());
    }
  }

  // ── Foreground message display ──────────────────────────────────────────────
  //
  // NOTE: there is intentionally NO foreground OS-notification path for chat.
  // Foreground → in-app banner only (main.dart). Background/terminated → the
  // background isolate (_firebaseMessagingBackgroundHandler) is the SOLE OS
  // renderer. The former _showLocalNotification / _showGroupedChatNotification
  // helpers were removed — they were unreferenced and contained a second
  // _localNotifications.show() path plus a "Someone" fallback that could emit a
  // duplicate card. Do not reintroduce a second render path here.

  /// Route the LOCAL notification that launched the app, if there was one.
  ///
  /// flutter_local_notifications calls onDidReceiveNotificationResponse only
  /// while the app is running. A tap that STARTS it — after a reboot, a
  /// swipe-away, or Android reclaiming the process — is handed over by
  /// getNotificationAppLaunchDetails() alone. Help24's chat pushes are
  /// data-only and drawn by the background isolate, so every tap on one made
  /// while the app was not running arrives this way. Found on device
  /// 2026-10-29: after a reboot the tap opened Discover instead of the chat.
  ///
  /// main.dart registers the tap callback in initState, before the bootstrap
  /// reaches [initialize], so the route is already listening.
  static Future<void> _deliverLocalLaunchTap() async {
    try {
      final details = await _localNotifications.getNotificationAppLaunchDetails();
      final response = details?.notificationResponse;
      if (details?.didNotificationLaunchApp != true || response == null) return;
      debugPrint('[FCM][TAP][LAUNCH] the app was started by a notification tap');
      _onLocalNotificationTap(response);
    } catch (e) {
      debugPrint('[FCM][TAP][LAUNCH][ERROR] $e');
    }
  }

  static String? _lastTapKey;
  static DateTime? _lastTapAt;

  /// Whether [response] is a tap to route, or a second delivery of one just
  /// routed. When a push has already started the process for its background
  /// handler, a single tap arrives through onDidReceiveNotificationResponse
  /// AND as the launch details — found on device 2026-10-29, where it opened
  /// the chat twice. A tapped notification is dismissed, so the same id +
  /// payload within a few seconds is the same tap; chat threads reuse one id
  /// with a new payload per message, so those still route.
  @visibleForTesting
  static bool shouldRouteTap(NotificationResponse response, DateTime now) {
    final key = '${response.id}|${response.payload}';
    final last = _lastTapAt;
    if (key == _lastTapKey && last != null && now.difference(last) < const Duration(seconds: 10)) {
      return false;
    }
    _lastTapKey = key;
    _lastTapAt = now;
    return true;
  }

  @visibleForTesting
  static void resetTapDedupeForTest() {
    _lastTapKey = null;
    _lastTapAt = null;
  }

  /// A button (Reply, Mark as read, Mute) or the notification itself.
  static void _onLocalNotificationResponse(NotificationResponse response) {
    if (ChatNotificationActions.isChatAction(response.actionId)) {
      unawaited(_handleChatAction(response));
      return;
    }
    _onLocalNotificationTap(response);
  }

  /// Opening a chat reads it: its notification goes, as in WhatsApp. Called
  /// by [ChatServiceSupabase.markMessagesSeen].
  static Future<void> clearChatNotification(String chatId) => _clearChat(chatId);

  static void _onLocalNotificationTap(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    if (!shouldRouteTap(response, DateTime.now())) {
      debugPrint('[FCM][TAP] the same tap delivered twice - routed once');
      return;
    }
    try {
      final data = jsonDecode(payload) as Map<String, dynamic>;
      debugPrint('[FCM][TAP] local notification tapped data=$data');
      _onLocalTapCallback?.call(data);
    } catch (e) {
      debugPrint('[FCM][TAP][ERROR] $e');
    }
  }

  // ── Message listeners ───────────────────────────────────────────────────────

  static void setupMessageHandlers({
    required void Function(RemoteMessage message) onForegroundMessage,
    required void Function(RemoteMessage message) onNotificationTap,
  }) {
    if (_handlersAttached) {
      debugPrint('[FCM][SETUP] handlers already attached - skipping (idempotency guard)');
      return;
    }
    _handlersAttached = true;
    _onNotificationTapCallback = onNotificationTap;
    try {
      FirebaseMessaging.onMessage.listen((RemoteMessage message) {
        final type     = message.data['type'] as String? ?? '';
        final emitter  = message.data['emitter'] as String?;
        final hasNotif = message.notification != null;

        // Full lifecycle trace. In FOREGROUND, EVERY push (even ones with a
        // notification block) is delivered here — so this is the definitive
        // place to count emitters. Send one message with the app open: if you
        // see TWO [FCM][FOREGROUND_HANDLER] logs, there are two emitters, and
        // the one with emitter≠nestjs / hasNotification=true is the duplicate.
        debugPrint('[FCM][REMOTE_RECEIVED] fg id=${message.messageId} type=$type '
            'emitter=$emitter hasNotification=$hasNotif data=${message.data}');
        debugPrint('[FCM][FOREGROUND_HANDLER] type=$type emitter=$emitter '
            'hasNotification=$hasNotif id=${message.messageId}');

        if (type == 'chat_message' && emitter != 'nestjs') {
          debugPrint('[FCM][FOREIGN_EMITTER] foreground chat push without emitter=nestjs '
              '(emitter=$emitter hasNotification=$hasNotif '
              'title=${message.notification?.title} body=${message.notification?.body}) '
              '- THIS is the duplicate source.');
        }

        // Foreground path: the in-app banner is the ONLY notification shown.
        // No _localNotifications.show() here — the OS tray notification is
        // exclusively the background isolate's job. (Showing one here was the
        // original double-notification bug.)
        debugPrint('[FCM][AUTO_NOTIFICATION_BLOCKED] type=$type foreground=true - OS notification suppressed; in-app banner only');
        // The push means the message reached this phone: the sender's
        // second tick. (An open chat then marks it read on its own.)
        final pushedChat = message.data['chat_id'] as String?;
        final me = AuthService.currentUserId;
        if (type == 'chat_message' && pushedChat != null && me != null) {
          DeliveryReceipts.acknowledge(uid: me, chatIds: [pushedChat]);
          // And into the chat database now, not at the next poll.
          ChatSync.instance.onPush(pushedChat);
        }
        onForegroundMessage(message);
      }, onError: (e) => debugPrint('[FCM][FG][ERROR] $e'));

      FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
        debugPrint('[FCM][OPENED] data=${message.data}');
        onNotificationTap(message);
      }, onError: (e) => debugPrint('[FCM][OPENED][ERROR] $e'));

      // NOTE: getInitialMessage() is deliberately NOT called here — see
      // [_deliverLaunchMessage]. Everything above is a static platform stream
      // and attaches with no Firebase app; `FirebaseMessaging.instance` is not.
    } catch (e) {
      debugPrint('[FCM][SETUP][ERROR] $e');
    }
  }

  /// Route the notification that LAUNCHED the app, if there was one.
  ///
  /// This used to sit at the end of [setupMessageHandlers], which runs from
  /// `initState` — before `Firebase.initializeApp()` has completed. Reaching
  /// `FirebaseMessaging.instance` there evaluates `Firebase.app()`, which
  /// throws `[core/no-app]`; the surrounding catch swallowed it and every
  /// launch logged `[FCM][SETUP][ERROR]`. The two listeners above survived
  /// (they are static platform streams and need no app), so the only casualty
  /// was this call — meaning a tap on a notification-block push that started
  /// the app from cold was never routed. `_handlersAttached` was already true
  /// by then, so no later call could repair it either.
  ///
  /// Called from [initialize], which runs only once `AppFirebase.isReady`.
  ///
  /// Help24's own chat pushes are data-only and rendered by the background
  /// isolate, so their launch taps arrive through the local-notifications
  /// plugin instead and were never affected. This closes the other door.
  static Future<void> _deliverLaunchMessage() async {
    try {
      final message = await FirebaseMessaging.instance.getInitialMessage();
      if (message == null) return;
      debugPrint('[FCM][INITIAL] data=${message.data}');
      _onNotificationTapCallback?.call(message);
    } catch (e) {
      debugPrint('[FCM][INITIAL][ERROR] $e');
    }
  }

  // ── Permission + Token ──────────────────────────────────────────────────────

  /// The OS's own answer — `NotificationManagerCompat.areNotificationsEnabled()`
  /// on Android, null elsewhere (the question then falls to FCM alone).
  ///
  /// This is the check FCM's authorizationStatus cannot replace: below
  /// Android 13 there is no runtime permission, so FCM reports `authorized`
  /// even when the user has the app's notifications switched off (§H1 —
  /// observed on a real Android 12 device with `allowNoti=false`).
  static Future<bool?> _osNotificationsEnabled() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.areNotificationsEnabled();
    } catch (e) {
      debugPrint('[FCM][PERMISSION][OS_CHECK][ERROR] $e');
      return null; // Unknown must not manufacture a false "blocked".
    }
  }

  /// Current capability WITHOUT prompting — safe to call from build paths.
  static Future<NotificationCapability> capability() async {
    try {
      final settings = await _messaging.getNotificationSettings();
      final status = settings.authorizationStatus;
      final fcmAuthorized = status == AuthorizationStatus.authorized ||
          status == AuthorizationStatus.provisional;
      return resolveNotificationCapability(
        fcmAuthorized: fcmAuthorized,
        osEnabled: await _osNotificationsEnabled(),
      );
    } catch (e) {
      debugPrint('[FCM][CAPABILITY][ERROR] $e');
      // Unknown: report enabled rather than alarm users over a failed probe.
      return NotificationCapability.enabled;
    }
  }

  /// The system page where an OS-level block is fixed. The app cannot flip
  /// that toggle itself — it can only take the user there.
  static Future<void> openSystemNotificationSettings() {
    return openAppSettings();
  }

  /// Prompt (Android 13+ shows the runtime dialog; older Androids no-op) and
  /// then report what is TRUE, with the OS state outranking Firebase's claim.
  static Future<NotificationCapability> _requestPermission() async {
    try {
      final settings = await _messaging.requestPermission(
        alert: true, badge: true, sound: true,
      );
      final status = settings.authorizationStatus;
      final fcmAuthorized = status == AuthorizationStatus.authorized ||
          status == AuthorizationStatus.provisional;
      final osEnabled = await _osNotificationsEnabled();
      final capability = resolveNotificationCapability(
        fcmAuthorized: fcmAuthorized,
        osEnabled: osEnabled,
      );
      debugPrint('[FCM][PERMISSION] fcm=$status osEnabled=$osEnabled → $capability');
      return capability;
    } catch (e) {
      debugPrint('[FCM][PERMISSION][ERROR] $e');
      return NotificationCapability.denied;
    }
  }

  static Future<void> _requestPermissionAndToken() async {
    final capability = await _requestPermission();
    // A hard denial skips registration. An OS-level block does NOT: the token
    // stays registered so delivery resumes the instant the user re-enables
    // notifications in settings — no app round trip required.
    if (capability == NotificationCapability.denied) return;
    try {
      _currentToken = await _messaging.getToken();
      if (_currentToken == null) return;
      final uid = AuthService.currentUserId;
      if (uid != null) {
        final prefs = await UserProfileService.getNotificationPrefs(uid);
        if (prefs.notificationsEnabled) {
          final saved = await UserProfileService.addFcmToken(uid, _currentToken!);
          debugPrint('[FCM][TOKEN] ${saved ? 'saved' : 'NOT saved'} for uid=$uid');
        }
      }
    } catch (e) {
      debugPrint('[FCM][TOKEN][ERROR] $e');
    }
  }

  static void _attachTokenRefreshListener() {
    if (_tokenRefreshListenerAttached) return;
    _tokenRefreshListenerAttached = true;
    FirebaseMessaging.instance.onTokenRefresh.listen((token) async {
      _currentToken = token;
      final uid = AuthService.currentUserId;
      if (uid == null || uid.isEmpty) return;
      final prefs = await UserProfileService.getNotificationPrefs(uid);
      if (!prefs.notificationsEnabled) return;
      final saved = await UserProfileService.addFcmToken(uid, token);
      debugPrint('[FCM][TOKEN_REFRESH] ${saved ? 'saved' : 'NOT saved'} for uid=$uid');
    }, onError: (e) => debugPrint('[FCM][TOKEN_REFRESH][ERROR] $e'));
  }

  // ── Login / logout token lifecycle ─────────────────────────────────────────

  static Future<void> onLogin(String uid) async {
    if (!AppFirebase.isReady || uid.isEmpty) return;
    try {
      _currentToken = await _messaging.getToken();
      if (_currentToken == null) {
        await _requestPermissionAndToken();
        return;
      }
      final prefs = await UserProfileService.getNotificationPrefs(uid);
      if (prefs.notificationsEnabled) {
        final saved = await UserProfileService.addFcmToken(uid, _currentToken!);
        debugPrint('[FCM][LOGIN] token ${saved ? 'saved' : 'NOT saved'} for uid=$uid');
      }
    } catch (e) {
      debugPrint('[FCM][LOGIN][ERROR] $e');
    }
  }

  /// Returns what is actually true after enabling, so the UI can tell the
  /// user when the OS toggle — which only they can flip — is the blocker.
  static Future<NotificationCapability> enableAndSaveToken(String uid) async {
    if (!AppFirebase.isReady || uid.isEmpty) return NotificationCapability.denied;
    // The PREFERENCE write is the part the switch reflects, so its failure must
    // reach the caller — swallowing it here left the toggle showing a state the
    // database had rejected. Everything below is best-effort token plumbing: a
    // saved preference with no token recovers on the next launch and must not
    // be reported to the user as a failed toggle.
    await UserProfileService.setNotificationsEnabled(uid, true);
    try {
      final capability = await _requestPermission();
      if (capability != NotificationCapability.denied) {
        // osBlocked still registers — see _requestPermissionAndToken.
        _currentToken = await _messaging.getToken();
        if (_currentToken != null) {
          await UserProfileService.addFcmToken(uid, _currentToken!);
        }
      }
      return capability;
    } catch (e) {
      debugPrint('[FCM][ENABLE][ERROR] $e');
      return NotificationCapability.denied;
    }
  }

  static Future<void> disableAndRemoveToken(String uid) async {
    if (uid.isEmpty) return;
    // Preference write first and unguarded, for the reason in
    // [enableAndSaveToken]: the caller must hear about a rejected write.
    await UserProfileService.setNotificationsEnabled(uid, false);
    try {
      if (_currentToken != null) {
        await UserProfileService.removeFcmToken(uid, _currentToken!);
      }
    } catch (e) {
      debugPrint('[FCM][DISABLE][ERROR] $e');
    }
  }

  /// Sign-out hygiene: unregister THIS device's token so a signed-out phone
  /// stops receiving the account's pushes. Unlike [disableAndRemoveToken],
  /// the user's notifications PREFERENCE is left untouched — they get pushes
  /// again on their next login (which re-saves a token).
  ///
  /// The token is asked for when this process never got it: after an offline
  /// launch FCM had nothing to give, and sign-out used to skip the removal
  /// altogether, leaving the phone registered to the account that left. (The
  /// next account's registration also reclaims the token — migration 121 — so
  /// this is the first defence, not the only one.)
  static Future<void> removeTokenOnLogout(String uid) async {
    if (uid.isEmpty) return;
    try {
      final token = _currentToken ??
          await _messaging.getToken().timeout(const Duration(seconds: 5));
      if (token != null && token.isNotEmpty) {
        await UserProfileService.removeFcmToken(uid, token);
        debugPrint('[FCM][LOGOUT] device token removed for uid=$uid');
      }
    } catch (e) {
      debugPrint('[FCM][LOGOUT][ERROR] $e');
    }
  }
}
