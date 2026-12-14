import 'package:flutter_test/flutter_test.dart';
import 'package:help24/services/sign_back_in.dart';

// "Sign back in to Help24 with Google" must be intelligent, not appear
// anyhow (owner, 2026-12-14). These pin when it may be asked for at all; the
// sheet itself only lists returning accounts and never signs in without a tap.
void main() {
  final now = DateTime(2026, 12, 14, 12);
  bool offer({
    bool isAndroid = true,
    bool signedIn = false,
    bool offline = false,
    bool dismissedThisSession = false,
    bool signedOutThisSession = false,
    DateTime? quietUntil,
  }) =>
      SignBackIn.shouldOffer(
        isAndroid: isAndroid,
        signedIn: signedIn,
        offline: offline,
        dismissedThisSession: dismissedThisSession,
        signedOutThisSession: signedOutThisSession,
        now: now,
        quietUntil: quietUntil,
      );

  test('offered on the sign-in screen of a signed-out, online Android phone', () {
    expect(offer(), isTrue);
  });

  test('never when signed in, offline or not on Android', () {
    expect(offer(signedIn: true), isFalse);
    expect(offer(offline: true), isFalse);
    expect(offer(isAndroid: false), isFalse);
  });

  test('a "no" is heard for the session', () {
    expect(offer(dismissedThisSession: true), isFalse);
  });

  test('not straight after signing out (usually switching accounts)', () {
    expect(offer(signedOutThisSession: true), isFalse);
  });

  test('two "no"s in a row keep it away for a week, then it may return', () {
    final quietUntil = now.add(SignBackIn.quietAfterTwoNos);
    expect(offer(quietUntil: quietUntil), isFalse);
    expect(
      SignBackIn.shouldOffer(
        isAndroid: true,
        signedIn: false,
        offline: false,
        dismissedThisSession: false,
        signedOutThisSession: false,
        now: quietUntil.add(const Duration(minutes: 1)),
        quietUntil: quietUntil,
      ),
      isTrue,
    );
    expect(SignBackIn.quietAfterTwoNos, const Duration(days: 7));
  });
}
