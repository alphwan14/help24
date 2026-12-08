import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// Device-local, per-user chat preferences: muted chats, cleared-conversation
/// watermarks and individually hidden ("delete for me") messages.
///
/// Deliberately local-only — none of these concepts exist server-side, and
/// they must never affect the other participant. Everything is keyed in
/// SharedPreferences so it survives restarts and is readable from the FCM
/// background isolate (notification suppression for muted chats).
///
/// Import discipline: dart + shared_preferences only, so the background
/// isolate can use it safely.
class ChatLocalPrefs {
  ChatLocalPrefs._();

  static const _kMutedChats = 'help24_muted_chats';
  static const _kClearedPrefix = 'help24_chat_cleared_';
  static const _kHiddenPrefix = 'help24_chat_hidden_';

  /// See the note in `CacheService`: one shared handle, so a session purge is
  /// immediately visible to the next read here.
  static Future<SharedPreferences> get _instance =>
      SharedPreferences.getInstance();

  // ── Mute ──────────────────────────────────────────────────────────────────

  /// In-memory mirrors for synchronous reads in build methods (tiles, menus).
  /// Populated by [ensureLoaded]; empty until then.
  static Set<String> _mutedCache = {};
  static final Map<String, DateTime> _clearedCache = {};
  static final Map<String, Set<String>> _hiddenCache = {};
  static bool _loaded = false;

  /// Whether the synchronous mirrors below hold this session's answers.
  static bool get isLoaded => _loaded;

  /// Drop the in-memory mirrors at the end of a session.
  ///
  /// Purging the SharedPreferences keys alone was not enough: these statics
  /// outlive the session, so the next account would keep answering mute and
  /// clear-watermark questions with the previous account's answers until the
  /// process restarted. Called by `SessionScope.endSession`.
  static void resetForSignOut() {
    _mutedCache = {};
    _clearedCache.clear();
    _hiddenCache.clear();
    _loaded = false;
  }

  /// Loads the muted set and clear-watermarks into memory once per session.
  /// Cheap; call from any screen that needs a synchronous answer.
  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    final prefs = await _instance;
    _mutedCache = (prefs.getStringList(_kMutedChats) ?? const []).toSet();
    for (final key in prefs.getKeys()) {
      if (key.startsWith(_kHiddenPrefix)) {
        _hiddenCache[key.substring(_kHiddenPrefix.length)] =
            _decodeIds(prefs.getString(key));
        continue;
      }
      if (!key.startsWith(_kClearedPrefix)) continue;
      final raw = prefs.getString(key);
      final parsed = raw != null ? DateTime.tryParse(raw) : null;
      if (parsed != null) {
        _clearedCache[key.substring(_kClearedPrefix.length)] = parsed;
      }
    }
    _loaded = true;
  }

  static bool isMutedSync(String chatId) => _mutedCache.contains(chatId);

  /// Authoritative check — reads storage. Safe from the background isolate.
  /// Reloads from disk so a mute toggled in the foreground isolate is seen.
  static Future<bool> isMuted(String chatId) async {
    if (chatId.isEmpty) return false;
    final prefs = await _instance;
    await prefs.reload();
    return (prefs.getStringList(_kMutedChats) ?? const []).contains(chatId);
  }

  static Future<bool> toggleMuted(String chatId) async {
    final prefs = await _instance;
    await ensureLoaded();
    final muted = _mutedCache.contains(chatId);
    if (muted) {
      _mutedCache.remove(chatId);
    } else {
      _mutedCache.add(chatId);
    }
    await prefs.setStringList(_kMutedChats, _mutedCache.toList());
    return !muted;
  }

  // ── Clear conversation (watermark) ────────────────────────────────────────

  /// Messages at or before this instant are hidden on this device.
  static Future<DateTime?> clearedBefore(String chatId) async {
    if (chatId.isEmpty) return null;
    final prefs = await _instance;
    final raw = prefs.getString('$_kClearedPrefix$chatId');
    if (raw == null || raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  /// Synchronous mirror for list tiles — lets the Messages tab suppress the
  /// last-message preview of a cleared conversation without an async gap.
  static DateTime? clearedBeforeSync(String chatId) => _clearedCache[chatId];

  static Future<void> setClearedBefore(String chatId, DateTime instant) async {
    if (chatId.isEmpty) return;
    final utc = instant.toUtc();
    _clearedCache[chatId] = utc;
    final prefs = await _instance;
    await prefs.setString('$_kClearedPrefix$chatId', utc.toIso8601String());
  }

  // ── Delete for me (hidden message ids) ────────────────────────────────────

  static Future<Set<String>> hiddenMessageIds(String chatId) async {
    if (chatId.isEmpty) return {};
    final prefs = await _instance;
    return _decodeIds(prefs.getString('$_kHiddenPrefix$chatId'));
  }

  /// Synchronous mirror, so a chat opens with "deleted for me" messages
  /// already gone instead of showing them for a frame and then removing them.
  static Set<String> hiddenMessageIdsSync(String chatId) =>
      {...?_hiddenCache[chatId]};

  static Set<String> _decodeIds(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list.map((e) => e.toString()).toSet();
    } catch (_) {
      return {};
    }
  }

  static Future<void> hideMessage(String chatId, String messageId) async {
    if (chatId.isEmpty || messageId.isEmpty) return;
    final prefs = await _instance;
    final ids = await hiddenMessageIds(chatId);
    ids.add(messageId);
    // Cap growth: nobody needs thousands of individually hidden messages.
    final trimmed = ids.length > 500 ? ids.skip(ids.length - 500).toSet() : ids;
    _hiddenCache[chatId] = trimmed;
    await prefs.setString('$_kHiddenPrefix$chatId', jsonEncode(trimmed.toList()));
  }
}
