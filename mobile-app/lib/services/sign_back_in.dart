import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// "SIGN BACK IN TO HELP24 WITH GOOGLE", OFFERED ONLY WHEN IT HELPS.
///
/// Android's Credential Manager sheet ("Continue as Lincoln"), owner request
/// 2026-12-14: "let it be intelligent, not just appear anyhow". The sheet
/// itself only lists Google accounts that have signed in to Help24 before and
/// never signs anyone in without a tap (android/.../SignBackIn.kt). This class
/// decides WHETHER to ask for it at all:
///
/// 1. Only from the sign-in screen, i.e. when the person has just shown they
///    want to sign in; never as a pop-up on its own.
/// 2. Not right after they signed out in this app session: someone who just
///    signed out is usually switching accounts, and being offered the one they
///    left is the opposite of help. It may be offered on a later visit.
/// 3. A "no" is heard: closed once, not again this session; closed twice in
///    a row, not for [quietAfterTwoNos]. Signing in with it resets the count.
/// 4. Not offline, and only on Android (the API is Android's).
///
/// The rules are pure ([shouldOffer]) so they are pinned by tests without a
/// phone; [offer] applies them and asks the platform.
class SignBackIn {
  SignBackIn._();

  static const MethodChannel _channel = MethodChannel('com.help24.help24/sign_back_in');

  /// How long two "no"s in a row keep the sheet away.
  static const Duration quietAfterTwoNos = Duration(days: 7);

  static const _kNos = 'sign_back_in_nos_v1';
  static const _kQuietUntil = 'sign_back_in_quiet_until_v1';

  // Per app session (memory only, on purpose).
  static bool _dismissedThisSession = false;
  static bool _signedOutThisSession = false;

  /// The account just signed out of: not offered again this session.
  static void noteSignedOut() => _signedOutThisSession = true;

  /// Whether to ask for the sheet now. Pure: every input is a parameter.
  @visibleForTesting
  static bool shouldOffer({
    required bool isAndroid,
    required bool signedIn,
    required bool offline,
    required bool dismissedThisSession,
    required bool signedOutThisSession,
    required DateTime now,
    DateTime? quietUntil,
  }) {
    if (!isAndroid || signedIn || offline) return false;
    if (dismissedThisSession || signedOutThisSession) return false;
    if (quietUntil != null && now.isBefore(quietUntil)) return false;
    return true;
  }

  /// Shows the sheet when the rules allow. Returns the Google ID token of the
  /// account the person chose ("Continue as …"), or null when nothing was
  /// shown, it was closed, or anything failed (the sign-in screen simply
  /// stays as it is). Never throws.
  static Future<SignBackInChoice?> offer({required bool signedIn, required bool offline}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final quietMs = prefs.getInt(_kQuietUntil);
      final allowed = shouldOffer(
        isAndroid: !kIsWeb && Platform.isAndroid,
        signedIn: signedIn,
        offline: offline,
        dismissedThisSession: _dismissedThisSession,
        signedOutThisSession: _signedOutThisSession,
        now: DateTime.now(),
        quietUntil: quietMs == null ? null : DateTime.fromMillisecondsSinceEpoch(quietMs),
      );
      if (!allowed) return null;

      final answer = await _channel.invokeMapMethod<String, dynamic>('offer');
      switch (answer?['result']) {
        case 'signedIn':
          await prefs.remove(_kNos);
          await prefs.remove(_kQuietUntil);
          final token = answer?['idToken'] as String?;
          if (token == null || token.isEmpty) return null;
          return SignBackInChoice(
            idToken: token,
            email: answer?['email'] as String?,
            name: answer?['name'] as String?,
          );
        case 'dismissed':
          _dismissedThisSession = true;
          final nos = (prefs.getInt(_kNos) ?? 0) + 1;
          await prefs.setInt(_kNos, nos);
          if (nos >= 2) {
            await prefs.setInt(
              _kQuietUntil,
              DateTime.now().add(quietAfterTwoNos).millisecondsSinceEpoch,
            );
          }
          return null;
        default:
          // "none": this phone has no returning account, nothing was shown.
          debugPrint('[SIGN_BACK_IN] ${answer?['result']} ${answer?['message'] ?? ''}');
          return null;
      }
    } catch (e) {
      debugPrint('[SIGN_BACK_IN] unavailable: $e');
      return null;
    }
  }

  @visibleForTesting
  static void resetSessionForTest() {
    _dismissedThisSession = false;
    _signedOutThisSession = false;
  }
}

/// The account picked in the sheet.
class SignBackInChoice {
  const SignBackInChoice({required this.idToken, this.email, this.name});
  final String idToken;
  final String? email;
  final String? name;
}
