class ApiConfig {
  /// The production API origin, on Help24's own domain.
  ///
  /// WHY THIS IS A NAMED CONSTANT AND NOT TWO LITERALS
  /// -------------------------------------------------
  /// [baseUrl] and [isOverridden] both need this value, and when it was
  /// spelled out twice the two could disagree — change one and every build
  /// silently reports itself as "overridden", which is precisely the signal
  /// that exists to catch a build pointed at the wrong server. One constant,
  /// one truth.
  ///
  /// WHY THE BRAND DOMAIN RATHER THAN THE HOSTING VENDOR'S
  /// -----------------------------------------------------
  /// `api.help24.co.ke` is a verified custom domain in front of the same
  /// service, serving byte-identical responses (health, config, feed, admin
  /// and 404 parity all confirmed before this switch). Using it keeps the
  /// hosting vendor's name out of the shipped binary, out of TLS SNI and out
  /// of anything a user or a network observer can read — the same white-label
  /// rule `AppUrls` applies to user-visible links.
  ///
  /// It is also the only URL that survives a hosting change: the vendor origin
  /// would have to be re-released through the Play Store, this one is a DNS
  /// edit. There is no certificate pinning in `network_security_config.xml`,
  /// so the switch needs nothing else.
  static const String productionOrigin = 'https://api.help24.co.ke';

  /// Backend origin.
  ///
  /// This defaults to [productionOrigin], so a release build is correct with
  /// no build flags at all. That default matters more than the override: this
  /// was previously hardcoded to a developer's LAN address, which meant every
  /// shipped APK sent M-Pesa, payout, chat-notification and routing traffic to
  /// a machine no user can reach — over cleartext HTTP, which release builds
  /// block anyway. Payments were dead in production and nothing said so.
  ///
  /// For local development against a backend on your own machine, override at
  /// build time (compile-time constant, so it works in any build mode):
  ///
  ///   flutter run --dart-define=HELP24_API_BASE_URL=http://192.168.1.171:3000
  ///
  /// Android emulator reaches the host at 10.0.2.2, not localhost:
  ///
  ///   flutter run --dart-define=HELP24_API_BASE_URL=http://10.0.2.2:3000
  ///
  /// Mirrors the admin dashboard, which resolves the same origin from
  /// NEXT_PUBLIC_BACKEND_URL with the same production fallback.
  static const String baseUrl = String.fromEnvironment(
    'HELP24_API_BASE_URL',
    defaultValue: productionOrigin,
  );

  /// True when [baseUrl] is not the production origin — i.e. a dart-define
  /// override is in effect. Useful for a startup log line so a build pointed at
  /// a laptop is obvious in the console instead of silently failing later.
  static const bool isOverridden = baseUrl != productionOrigin;

  /// Where chat photos and documents are stored and read: the files endpoint
  /// (a Cloudflare Worker, `workers/help24-files`), never storage directly.
  /// Every attachment is private; this host checks that the caller is in the
  /// conversation before it hands over a byte. See services/chat_attachments.dart.
  ///
  ///   flutter run --dart-define=HELP24_FILES_BASE_URL=http://10.0.2.2:8787
  static const String filesBaseUrl = String.fromEnvironment(
    'HELP24_FILES_BASE_URL',
    defaultValue: 'https://files.help24.co.ke',
  );

  /// Client bootstrap configuration: kill switches, maintenance notice, the
  /// minimum-version gate and the operational tunables. Public by design — it
  /// must be readable before sign-in, and during an incident it is the one
  /// document that has to arrive. See services/remote_config_service.dart.
  static const String clientConfig     = '$baseUrl/config';

  static const String initiatePayment  = '$baseUrl/mpesa/initiate';
  static const String paymentStatus    = '$baseUrl/mpesa/status';
  static const String releasePayout    = '$baseUrl/mpesa/release-payout';
  /// Materials Advance: `/{postId}?user_id=` (quote) and `/{postId}/release` (send).
  static const String materialsAdvance = '$baseUrl/mpesa/materials-advance';
  /// What paying for a job costs: `/{postId}?user_id=`. The payment screen
  /// shows this, never a fee it worked out itself (repeat jobs pay less).
  static const String paymentQuote     = '$baseUrl/mpesa/quote';
  /// Hire again: `/options?user_id=&provider_id=`, POST (request),
  /// `/jobs/{postId}/hire-again/accept` and `/close`.
  static const String hireAgain        = '$baseUrl/jobs/hire-again';
  static const String chatNotify       = '$baseUrl/notifications/chat-message';
  /// Mark as read / Reply on a chat notification (notification_service.dart).
  static const String chatRead         = '$baseUrl/notifications/chat-read';
  static const String chatReply        = '$baseUrl/notifications/chat-reply';
  /// Journey ETA / distance / polyline. Proxied because the Google Routes key
  /// is a server key — Routes is a web service and cannot be locked to an
  /// Android package + SHA-1 the way the Maps SDK key is.
  static const String routesCompute    = '$baseUrl/routes/compute';
}
