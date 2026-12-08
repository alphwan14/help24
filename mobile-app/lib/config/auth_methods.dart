/// Which ways in are switched on.
///
/// PHONE SIGN-IN IS OFF (owner decision, 2026-12-07). Firebase refuses to send
/// the code: `17093 missing-client-identifier`, because Play Integrity needs
/// the app's SHA-256 fingerprints registered in the Firebase console, and
/// reCAPTCHA fallback fails too (memory: firebase-config-gaps, proven on the
/// S20+). Every phone attempt therefore ended in "We couldn't verify your
/// device". Until that is fixed the button says so before anyone tries.
///
/// To switch it back on: register the release and debug SHA-256 in Firebase
/// (Project settings, Android app), enable Play Integrity, prove one code
/// arrives on a real phone, then set this to true. It covers both sign-in
/// and "Add phone number" under Sign-in methods (the same OTP).
const bool kPhoneSignInEnabled = false;

/// What a switched-off phone option says. Short and true: it is not broken
/// for this user, it is not offered yet.
const String kPhoneSignInUnavailable = 'Phone sign-in coming soon';
