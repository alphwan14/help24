import 'dart:async';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'config/app_firebase.dart';
import 'http_client_with_token.dart';
import 'l10n/app_localizations.dart';
import 'models/post_model.dart';
import 'models/theme_preference.dart';
import 'providers/app_provider.dart';
import 'providers/auth_provider.dart';
import 'providers/connectivity_provider.dart';
import 'providers/locale_provider.dart';
import 'providers/location_provider.dart';
import 'screens/account_status_screen.dart';
import 'screens/applications_screen.dart';
import 'screens/approve_or_dispute_screen.dart';
import 'screens/dispute_thread_screen.dart';
import 'screens/job_lifecycle_screen.dart';
import 'screens/review_submission_screen.dart';
import 'screens/support_thread_screen.dart';
import 'screens/home_screen.dart';
import 'screens/messages_screen.dart';
import 'screens/notifications_screen.dart';
import 'screens/post_by_id_screen.dart';
import 'services/profile_snapshot_cache.dart';
import 'services/agent_code_service.dart';
import 'services/app_updater.dart';
import 'services/provider_card_link.dart';
import 'services/account_status_service.dart';
import 'services/auth_service.dart';
import 'services/cache_service.dart';
import 'services/category_schema_service.dart';
import 'services/chat_attachments.dart';
import 'services/chat_service_supabase.dart';
import 'services/feed_snapshot.dart';
import 'services/location_registry.dart';
import 'services/profession_registry.dart';
import 'services/chat_local_prefs.dart';
import 'services/chat_media_store.dart';
import 'services/chat_store.dart';
import 'services/diagnostic_service.dart';
import 'services/journey_engine.dart';
import 'services/launch_sequence.dart';
import 'services/notification_service.dart';
import 'services/notification_store.dart';
import 'services/outbox_store.dart';
import 'services/remote_config_service.dart';
import 'services/reputation_service.dart';
import 'services/session_scope.dart';
import 'services/startup_prefetch.dart';
import 'services/supabase_auth_bridge.dart';
import 'services/support_photo_cache.dart';
import 'services/terms_acceptance.dart';
import 'screens/terms_acceptance_screen.dart';
import 'theme/app_theme.dart';
import 'utils/error_mapper.dart';
import 'utils/one_at_a_time.dart';
import 'utils/plain_copy.dart';
import 'theme/system_bars.dart';
import 'widgets/launch_splash.dart';
import 'widgets/notification_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
final GlobalKey<ScaffoldMessengerState> _scaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// Tracks which chatId the user is currently viewing so foreground
/// notifications for that specific chat are suppressed (they already see it).
/// Updated by ChatScreen via AppProvider.setActiveChatId().
String? _activeChatId;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Inter is bundled rather than fetched (see pubspec.yaml), and the SIL Open
  // Font License requires the notice to travel with every copy of the font —
  // including the copy inside a shipped APK, not just the one in the repo.
  // Registering it here puts it on the app's own licences page beside every
  // package licence Flutter collects automatically.
  //
  // Lazy by contract: LicenseRegistry only drains these streams when something
  // actually asks for the licence list, so this costs nothing at launch.
  LicenseRegistry.addLicense(() async* {
    final ofl = await rootBundle.loadString('assets/fonts/OFL.txt');
    yield LicenseEntryWithLineBreaks(const ['Inter'], ofl);
  });

  // Initialize Supabase with the custom HTTP client so Firebase-exchanged JWTs
  // are injected into every PostgREST request — this gives the `authenticated`
  // role after login (required for RLS-protected tables like notifications).
  await Supabase.initialize(
    url: 'https://taohzhnvaitrpxcyjflq.supabase.co',
    anonKey: 'sb_publishable_WQYHVfGzH-VKqkM2WLT-8A_NjQ6WeZD',
    httpClient: HttpClientWithToken(),
  );

  // Use the time the native splash is still on screen: start Firebase init
  // (auth/session restore depends on it — the background bootstrap awaits the
  // SAME memoized future) and fire the first-screen data fetches NOW instead
  // of after the first frame. Both are unawaited: startup time is unchanged,
  // and on failure the app falls back to its existing load paths.
  unawaited(AppFirebase.initialize());
  StartupPrefetch.begin();
  // Arm the launch deadline from the same instant the prefetch starts, so the
  // clock covers the whole launch — Firebase's session restore included — and
  // not just the part after a widget tree exists. StartupGate holds the splash
  // until this says the feed is final, or until the deadline expires.
  LaunchSequence.begin();
  // Warm the muted-chats set for synchronous reads in list tiles and menus.
  unawaited(ChatLocalPrefs.ensureLoaded());
  // Pull the persisted reputation cache into memory now, so the first feed
  // cards and the first applicant list paint their trust signals from disk
  // instead of re-earning them over the network on every cold start.
  unawaited(ReputationService.restore());

  // Journey recovery: if the process died mid-journey, silently re-own it so
  // the traveller never has to notice. Short delay lets Firebase restore the
  // session first; if auth lands later anyway, the engine's keepalive beats
  // heal the journey on their own (interrupted → travelling).
  unawaited(Future.delayed(const Duration(seconds: 4), () async {
    await SupabaseAuthBridge.ensureSessionAsync();
    await JourneyEngine.instance.resumePersisted();
  }));

  // Load persisted theme before first frame — prevents any dark/light flicker.
  // Device Default resolves against the OS brightness the platform reports at
  // launch, so a system-themed user also gets the correct first frame.
  final prefs = await SharedPreferences.getInstance();
  final themePreference = await AppProvider.loadThemePreference(prefs);
  // Terms acceptance, from the same preloaded prefs: known before the first
  // frame, so StartupGate decides synchronously (no wait added to the launch).
  TermsAcceptance.load(prefs);
  // The last known profile, so Profile paints complete on its first frame.
  ProfileSnapshotCache.load(prefs);

  // Decode the splash badge before the first frame. See LaunchSplash.warm.
  await LaunchSplash.warm();

  runApp(Help24App(initialTheme: themePreference));
  // An agent link (help24.co.ke/a/<CODE>) can be what launched the app; it is
  // kept as a pending code and claimed once someone is signed in (HomeScreen).
  unawaited(AgentCodeService.init());
  // A provider's card link (help24.co.ke/p/<id>) opens their profile from Home.
  unawaited(ProviderCardLink.init());
}

class Help24App extends StatefulWidget {
  final ThemePreference initialTheme;

  const Help24App({super.key, this.initialTheme = ThemePreference.system});

  @override
  State<Help24App> createState() => _Help24AppState();
}

class _Help24AppState extends State<Help24App> with WidgetsBindingObserver {
  Future<void>? _bootstrapFuture;

  /// Observed so "Device Default" reacts the moment the OS flips (manual
  /// toggle or a scheduled night mode) — MaterialApp re-themes itself from
  /// ThemeMode.system, but the system UI overlay style below is ours to keep
  /// in sync.
  @override
  void didChangePlatformBrightness() {
    super.didChangePlatformBrightness();
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    NotificationService.setNavigatorKey(_navigatorKey);
    NotificationService.setupMessageHandlers(
      onForegroundMessage: _onForegroundMessage,
      onNotificationTap: _onNotificationTap,
    );
    // Route taps on local notifications (produced while app is in foreground)
    // through the same handler as FCM opened-app taps.
    NotificationService.setOnLocalNotificationTap((data) {
      _onNotificationTap(RemoteMessage(data: data));
    });
    // A refusal that turns out to be an account restriction refreshes the
    // standing the banner and the pre-flight gates read. Single-flight, and a
    // no-op while signed out.
    ErrorMapper.onAccountRestricted = () => unawaited(AccountStatusStore.instance.refresh());
    _bootstrapFuture = _runBackgroundBootstrap();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _runBackgroundBootstrap() async {
    try {
      // Client configuration, DISK ONLY at this point — the cached document (or
      // the compiled defaults on a fresh install) plus the running app version.
      // Awaited because two things read it before the first frame settles: the
      // hard-update gate in HomeScreen.build, and the kill switches. It is a
      // SharedPreferences read and a platform version lookup, so it costs a
      // frame at most and touches no network — the fetch happens after the
      // first frame (HomeScreen's post-frame callback) precisely so the launch
      // transaction keeps no network dependency.
      await RemoteConfigService.instance.warmUp();
      // Downloaded updates live in the cache: an installed one leaves its file
      // behind, and an update no longer offered is not worth keeping.
      {
        final rc = RemoteConfigService.instance;
        final wanted = rc.suggestsUpdate || rc.requiresHardUpdate
            ? UpdateTarget.fromConfig(rc.config.minVersion)
            : null;
        unawaited(AppUpdater.instance.cleanup(keep: wanted));
      }
      // Warm the category registry (cache-first, 24h TTL) so feed cards can
      // resolve highlight chips without opening the Post screen. Fire-and-
      // forget: never blocks startup, never throws.
      unawaited(CategorySchemaService.instance.warmUp());
      // Same contract for the profession registry: the profile's profession
      // selector, every profession chip and the become-a-provider gate all
      // read it synchronously and fall back to the bundled list, so this
      // warm-up is a freshness optimisation and never a dependency.
      unawaited(ProfessionRegistry.instance.warmUp());
      // And the location registry: the posting flow, the filters and the feed's
      // "near you" prioritisation all read it synchronously off the bundled
      // dataset, so this warm-up only ever upgrades what is already usable.
      unawaited(LocationRegistry.instance.warmUp());
      // ✅ Supabase is already initialized in main() - don't reinitialize!
      // Join the Firebase init started in main() (memoized — never runs twice).
      await AppFirebase.initialize();

      // Session hygiene, before any screen can read a cache. Destroys every
      // user-scoped key that does NOT belong to the restored session: data left
      // by a previous account, and the pre-scoping device-global keys that
      // caused the cross-account leak. Devices that ran the leaking build are
      // cleaned on their first launch after this update.
      // The in-memory mirror of the message cache is user-owned like the disk
      // entries it mirrors, so it must be reset at a session boundary too.
      SessionScope.instance.register(const MessageMemoScope());
      // The outbox holds the user's own unsent words, keyed by uid on disk and
      // mirrored in memory for the session. Both halves are user-owned, so it
      // registers here like every other user-scoped store.
      SessionScope.instance.register(OutboxStore.instance);
      // Whether this account is restricted is its own business: the standing,
      // and the record of which restrictions were already explained, reset
      // with the session like every other user-owned store.
      SessionScope.instance.register(AccountStatusStore.instance);
      // Chat photos cached on disk are the conversation's own content: the
      // next account on this phone must not find them.
      SessionScope.instance.register(const ChatAttachmentScope());
      // So are the Message Help24 photos this phone keeps.
      SessionScope.instance.register(const SupportPhotoScope());
      // The chat database and the chat media beside it: deleted at sign-out
      // (and ONLY then — not on a 401, an expired token or an app update).
      SessionScope.instance.register(ChatStore.instance);
      final restoredUid = await _restoredUid();
      // Includes another account's chat database and media (ChatStore is a
      // SessionPurgeable), left by a sign-out the process did not live to
      // finish — gone before anything can read them.
      await SessionScope.instance.purgeForeignScopes(restoredUid);
      await ChatMediaStore.init();
      // Open (and, on the first launch after an update, migrate) this account's
      // chat database now, so the Messages tab's first read does not pay for it.
      if (restoredUid != null && restoredUid.isNotEmpty) {
        unawaited(ChatStore.instance.open(restoredUid));
      }

      if (AppFirebase.isReady) {
        await NotificationService.initialize();
      }
      if (kDebugMode) {
        unawaited(DiagnosticService.runDiagnostics());
        unawaited(DiagnosticService.testUpload());
      }
    } catch (e) {
      debugPrint('Background bootstrap error: $e');
    }
  }

  /// The uid of the session Firebase restored from disk, once it is KNOWN.
  ///
  /// `currentUser` is null for a short window after `initializeApp` while
  /// persistence is still being read, so asking it directly would sometimes
  /// report "signed out" for a user who is signed in — and the session sweep
  /// would then delete that user's own caches. `authStateChanges` emits exactly
  /// once persistence has settled, which is the signal we actually need.
  ///
  /// On timeout we fall back to `currentUser` rather than to null: guessing
  /// "signed out" is the answer that destroys data, so it is never the default.
  Future<String?> _restoredUid() async {
    if (!AppFirebase.isReady) return null;
    try {
      final user = await AuthService.authStateChanges.first
          .timeout(const Duration(seconds: 5));
      return user?.uid;
    } catch (_) {
      return AuthService.currentFirebaseUser?.uid;
    }
  }

  /// The uid to route a notification tap as — waiting for the session if the
  /// app is still starting up.
  ///
  /// WHY THIS IS NOT JUST `context.read<AuthProvider>().currentUserId`
  /// -----------------------------------------------------------------
  /// There are two clocks. `AuthProvider` is created in the MultiProvider at
  /// roughly +10ms and its `initialize()` bails immediately because Firebase
  /// is not ready yet; nothing retries it until `StartupGate` does, after the
  /// bootstrap future resolves. A notification tap, meanwhile, is delivered as
  /// soon as the local-notifications plugin initialises — measured at +183ms
  /// on a Galaxy S20+. In that window the provider truthfully reports null for
  /// a user who is signed in, and every caller that treated null as "signed
  /// out" dropped the tap on the floor.
  ///
  /// So: take the provider's answer when it HAS one (the warm case, no await),
  /// and otherwise wait for Firebase's own restored session, which is the
  /// earlier and more authoritative of the two clocks. Bounded by the 5s
  /// timeout inside [_restoredUid]; a genuinely signed-out user still ends up
  /// at null, just later.
  Future<String?> _routingUid(BuildContext context) async {
    final known = context.read<AuthProvider>().currentUserId;
    if (known != null && known.isNotEmpty) return known;
    await AppFirebase.initialize(); // memoized — joins the in-flight init
    return _restoredUid();
  }

  Future<void> _onForegroundMessage(RemoteMessage message) async {
    final data = message.data;
    final chatId = (data['chatId'] ?? data['chat_id']) as String?;
    final type = (data['type'] as String?) ?? '';
    final postId = (data['post_id'] ?? data['postId']) as String?;

    // A push proves a row was written. Realtime normally delivers it too and the
    // store de-duplicates by id, so this costs nothing when both arrive — but a
    // dropped websocket would otherwise leave the badge stale until the next
    // resume, on exactly the notification the user was pushed about.
    if (type != 'chat_message') {
      unawaited(NotificationStore.instance.refresh());
    }
    // A decision about this account just landed: re-read the standing now, so
    // the banner and the gates do not wait for the next resume.
    if (type.startsWith('account_')) {
      unawaited(AccountStatusStore.instance.refresh());
    }

    // Suppress if the user is actively viewing this chat.
    final ctx = _navigatorKey.currentContext;
    final activeChatId = ctx != null ? ctx.read<AppProvider>().activeChatId : _activeChatId;
    if (chatId != null && chatId.isNotEmpty && chatId == activeChatId) {
      debugPrint('main: suppressing foreground notification for active chat $chatId');
      return;
    }

    // Muted chats: no banner (the unread badge still updates via the list).
    if (type == 'chat_message' &&
        chatId != null &&
        chatId.isNotEmpty &&
        await ChatLocalPrefs.isMuted(chatId)) {
      debugPrint('main: suppressing foreground notification for muted chat $chatId');
      return;
    }

    // Chat data-only payloads carry sender_name / message_preview — not
    // title / body — because the notification field is intentionally absent
    // (we want MessagingStyle, not FCM auto-display).  Use the right keys.
    final String title;
    final String body;
    if (type == 'chat_message') {
      title = (data['sender_name'] as String?) ??
              message.notification?.title ??
              'New message';
      body  = (data['message_preview'] as String?) ??
              message.notification?.body ??
              '';
    } else {
      // System copy from the server: no em dashes (utils/plain_copy.dart).
      title = plainCopy(message.notification?.title ??
              (data['title'] as String?) ??
              'Help24');
      body  = plainCopy(message.notification?.body ??
              (data['body'] as String?) ??
              'You have a new notification');
    }

    final context = _navigatorKey.currentContext;
    if (context == null || !context.mounted) {
      debugPrint('main: foreground context unavailable - OS notification shown by NotificationService');
      return;
    }

    // Banner tap → route to the exact destination (same router as push notification taps).
    final onTap = () => unawaited(
      _routeNotification(context, type: type, chatId: chatId, postId: postId, data: data),
    );

    // The sender's photo, if this device already has it. Read straight out of
    // the conversation list AppProvider loaded when the home screen mounted —
    // no query is issued to decorate a banner, and a chat this device has
    // never opened falls back to the sender's initials.
    var avatarUrl = '';
    if (type == 'chat_message' && chatId != null && chatId.isNotEmpty) {
      for (final c in context.read<AppProvider>().conversations) {
        if (c.id == chatId) {
          avatarUrl = c.userAvatar;
          break;
        }
      }
    }

    NotificationBannerOverlay.show(
      context: context,
      // The navigator's OWN overlay — an ancestor lookup from
      // `currentContext` finds no Overlay and used to throw.
      overlay: _navigatorKey.currentState?.overlay,
      title: title,
      body: body,
      // Presentation only: picks the eyebrow label, icon and tone from the
      // notification registry. Routing stays entirely in onTap above.
      type: type,
      avatarUrl: avatarUrl,
      onTap: onTap,
    );
  }

  /// [uid] is passed in, never re-read from the provider. The caller has
  /// already resolved it (see _routingUid) and on a cold launch the provider
  /// is still null at this point — reading it again would re-introduce exactly
  /// the race the caller just waited out.
  Future<void> _openChat(BuildContext context, String chatId, String uid) async {
    if (uid.isEmpty) return;
    debugPrint('[NAV][OPEN_CHAT] chatId=$chatId');

    // Load the partner's name and avatar so the chat header shows the real user.
    String userName = 'Chat';
    String userAvatar = '';
    String participantId = '';
    String? postId;
    String? postTitle;
    try {
      final chatRow = await Supabase.instance.client
          .from('chats')
          .select(ChatServiceSupabase.chatRowSelect)
          .eq('id', chatId)
          .maybeSingle();
      if (chatRow != null) {
        final u1 = chatRow['user1'] as String? ?? '';
        final u2 = chatRow['user2'] as String? ?? '';
        postId = ChatServiceSupabase.postIdOf(chatRow);
        postTitle = ChatServiceSupabase.postTitleOf(chatRow);
        participantId = (u1 == uid) ? u2 : u1;
        if (participantId.isNotEmpty) {
          // Same columns the chat list resolves avatars from (avatar_url with
          // profile_image fallback) — profile_picture_url does not exist.
          final userRow = await Supabase.instance.client
              .from('public_profiles')
              .select('name, avatar_url, profile_image')
              .eq('id', participantId)
              .maybeSingle();
          userName = (userRow?['name'] as String?) ?? 'Chat';
          final avatar = (userRow?['avatar_url'] as String?)?.trim() ?? '';
          final profileImage = (userRow?['profile_image'] as String?)?.trim() ?? '';
          userAvatar = avatar.isNotEmpty ? avatar : profileImage;
        }
      }
    } catch (e) {
      debugPrint('[NAV][OPEN_CHAT] partner name load failed: $e');
    }

    if (!context.mounted) return;
    final conv = Conversation(
      id: chatId,
      participantId: participantId,
      userName: userName,
      userAvatar: userAvatar,
      lastMessage: '',
      lastMessageTime: DateTime.now(),
      postId: postId,
      postTitle: postTitle,
    );
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChatScreen(conversation: conv, currentUserId: uid),
      ),
    );
  }

  void _openNotificationsScreen(BuildContext context) {
    final uid = context.read<AuthProvider>().currentUserId;
    if (uid == null || uid.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => NotificationsScreen(userId: uid)),
    );
  }

  /// Centralized deep-link router. Every notification type maps to a specific screen.
  /// One notification open at a time (push, banner or the bell share the
  /// key), held until the opened screen is closed: taps that pile up on a
  /// slow network do nothing instead of each pushing a copy (owner report
  /// 2026-12-14, utils/one_at_a_time.dart).
  Future<void> _routeNotification(
    BuildContext context, {
    required String type,
    String? chatId,
    String? postId,
    required Map<String, dynamic> data,
  }) =>
      OneAtATime.run('notifications:open', () => _routeNotificationNow(
            context,
            type: type,
            chatId: chatId,
            postId: postId,
            data: data,
          ));

  Future<void> _routeNotificationNow(
    BuildContext context, {
    required String type,
    String? chatId,
    String? postId,
    required Map<String, dynamic> data,
  }) async {
    // Resolved, not read. A tap that COLD-LAUNCHES the app arrives ~200ms in,
    // and AuthProvider is not populated by then: its `initialize()` returns
    // early while Firebase is still starting, and only StartupGate re-runs it
    // once the bootstrap future completes (~2.5s). A synchronous read here
    // therefore answered "signed out" for a signed-in user and this method
    // returned — silently. The notification opened the app on Discover and the
    // conversation was simply lost. See _routingUid.
    final uid = await _routingUid(context);
    if (uid == null || uid.isEmpty) return;
    if (!context.mounted) return;

    switch (type) {
      // ── Chat message → open the exact conversation ─────────────────────────
      case 'chat_message':
        if (chatId != null && chatId.isNotEmpty) {
          await _openChat(context, chatId, uid);
        }
        break;

      // ── Provider selected → open the job chat (next step: secure payment) ──
      case 'provider_selected':
        if (chatId != null && chatId.isNotEmpty) {
          await _openChat(context, chatId, uid);
        } else if (postId != null && postId.isNotEmpty) {
          await _findAndOpenChat(context, postId: postId, uid: uid);
        }
        break;

      // ── Hire again → the job, where Accept/Decline or Pay is ───────────────
      case 'hire_again_requested':
      case 'hire_again_accepted':
      case 'hire_again_declined':
      case 'hire_again_withdrawn':
      // The provider is off a cancelled job, so its lifecycle would refuse them.
      case 'job_cancelled':
        if (postId != null && postId.isNotEmpty) {
          await _openPost(context, postId: postId);
        } else {
          _openNotificationsScreen(context);
        }
        break;

      // ── Money + dispute lifecycle → unified Job Lifecycle Detail ───────────
      case 'payment_secured':
      case 'payout_released':
      case 'escrow_released':
      case 'job_approved':
      case 'dispute_opened':
      case 'dispute_resolved_release':
      case 'dispute_resolved_refund':
      case 'dispute_resolved_partial':
        if (postId != null && postId.isNotEmpty) {
          _openLifecycleScreen(context, postId: postId);
        } else {
          _openNotificationsScreen(context);
        }
        break;

      // ── Dispute communication → open the dispute conversation thread ───────
      case 'dispute_message':
      case 'dispute_evidence_requested':
      case 'dispute_evidence_uploaded':
        final disputeId = data['dispute_id'] as String?;
        if (disputeId != null && disputeId.isNotEmpty) {
          _openDisputeThread(context, disputeId: disputeId);
        } else if (postId != null && postId.isNotEmpty) {
          _openLifecycleScreen(context, postId: postId);
        } else {
          _openNotificationsScreen(context);
        }
        break;

      // ── Completion requested → open approve/dispute screen ─────────────────
      case 'completion_requested':
        if (postId != null && postId.isNotEmpty) {
          await _openApprovalScreen(context, postId: postId, clientUserId: uid);
        }
        break;

      // ── Review requested → open review submission (entry point 3) ──────────
      case 'review_requested':
        if (postId != null && postId.isNotEmpty) {
          debugPrint('[NAV][OPEN_REVIEW] postId=$postId');
          await Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => ReviewSubmissionScreen(postId: postId, clientUserId: uid),
          ));
        }
        break;

      // ── Request rescue → the request itself, where they can send an offer ──
      // Sent from the admin dashboard to providers whose work matches an open
      // request (backend RequestRescueService). data = { post_id, sent_by }.
      case 'request_match':
        final listingId = (data['listing_id'] as String?) ?? postId;
        if (listingId != null && listingId.isNotEmpty) {
          await _openPost(context, postId: listingId);
        } else {
          _openNotificationsScreen(context);
        }
        break;

      // ── Provider applied → open applications screen ────────────────────────
      case 'provider_applied':
        if (postId != null && postId.isNotEmpty) {
          await _openApplicationsScreen(context, postId: postId);
        } else {
          _openNotificationsScreen(context);
        }
        break;

      // ── Account standing → the person's own status, and how to get help ───
      // These payloads carry no ids (data is {} on purpose: a notification row
      // is not the place for moderation detail), so the screen reads the
      // standing itself.
      case 'account_warning':
      case 'account_suspended':
      case 'account_banned':
      case 'account_restricted':
      case 'account_restored':
      case 'content_removed':
        debugPrint('[NAV][OPEN_ACCOUNT_STATUS] type=$type');
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => const AccountStatusScreen(),
        ));
        break;

      // ── Help24 answered the member's message (Message Help24) ─────────────
      case 'support_reply':
        debugPrint('[NAV][OPEN_SUPPORT_THREAD]');
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => const SupportThreadScreen(),
        ));
        break;

      default:
        debugPrint('[NAV][NOTIFICATION_OPEN] unhandled type=$type → NotificationsScreen');
        _openNotificationsScreen(context);
        break;
    }
  }

  /// Open a listing on the same detail screen Discover uses. The navigator is
  /// taken before the fetch: `context` is not safe to use after an await.
  /// Opens on the tap and loads there (PostByIdScreen warms the author's face
  /// too), instead of fetching first with nothing on screen; a post that is
  /// gone says so in place.
  Future<void> _openPost(BuildContext context, {required String postId}) async {
    debugPrint('[NAV][OPEN_POST] postId=$postId');
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => PostByIdScreen(postId: postId)));
  }

  /// Open the unified Job Lifecycle Detail screen (the destination for all
  /// money + dispute lifecycle notifications). The screen loads its own state.
  void _openLifecycleScreen(BuildContext context, {required String postId}) {
    debugPrint('[NAV][OPEN_LIFECYCLE] postId=$postId');
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => JobLifecycleScreen(postId: postId),
    ));
  }

  /// Open the participant dispute conversation. Destination for all
  /// dispute_message / dispute_evidence_* notifications (deep-linked by dispute_id).
  void _openDisputeThread(BuildContext context, {required String disputeId}) {
    debugPrint('[NAV][OPEN_DISPUTE_THREAD] disputeId=$disputeId');
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DisputeThreadScreen(disputeId: disputeId),
    ));
  }

  /// Find and open the chat for a post, querying Supabase if chatId not in payload.
  Future<void> _findAndOpenChat(
    BuildContext context, {
    required String postId,
    required String uid,
  }) async {
    try {
      final res = await Supabase.instance.client
          .from('chats')
          .select('id')
          .eq('post_id', postId)
          .or('user1.eq.$uid,user2.eq.$uid')
          .maybeSingle();
      final foundChatId = res?['id'] as String?;
      if (foundChatId != null && foundChatId.isNotEmpty && context.mounted) {
        debugPrint('[NAV][OPEN_CHAT] resolved chatId=$foundChatId for postId=$postId');
        await _openChat(context, foundChatId, uid);
      } else if (context.mounted) {
        debugPrint('[NAV][OPEN_CHAT] no chat found for postId=$postId - fallback');
        _openNotificationsScreen(context);
      }
    } catch (e) {
      debugPrint('[NAV][OPEN_CHAT][ERROR] $e');
      if (context.mounted) _openNotificationsScreen(context);
    }
  }

  /// Open the self-loading ApproveOrDisputeScreen. Routing requires only post_id
  /// + current user; the screen loads its own data from GET /jobs/:postId/lifecycle.
  /// No Supabase reads here, so navigation never depends on RLS and never falls
  /// back to Messages/Notifications.
  Future<void> _openApprovalScreen(
    BuildContext context, {
    required String postId,
    required String clientUserId,
  }) async {
    debugPrint('[NAV][OPEN_APPROVAL] postId=$postId');
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ApproveOrDisputeScreen(
        postId: postId,
        clientUserId: clientUserId,
      ),
    ));
  }

  /// Open ApplicationsScreen by fetching post data for the given postId.
  Future<void> _openApplicationsScreen(
    BuildContext context, {
    required String postId,
  }) async {
    final uid = context.read<AuthProvider>().currentUserId;
    if (uid == null) return;
    try {
      final post = await Supabase.instance.client
          .from('posts')
          .select('id, title, author_user_id')
          .eq('id', postId)
          .maybeSingle();

      if (!context.mounted) return;
      if (post == null) {
        _openNotificationsScreen(context);
        return;
      }

      debugPrint('[NAV][OPEN_APPLICATIONS] postId=$postId');
      Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ApplicationsScreen(
          postId: postId,
          postTitle: post['title'] as String? ?? 'Job',
          authorUserId: post['author_user_id'] as String? ?? uid,
        ),
      ));
    } catch (e) {
      debugPrint('[NAV][OPEN_APPLICATIONS][ERROR] $e');
      if (context.mounted) _openNotificationsScreen(context);
    }
  }

  void _onNotificationTap(RemoteMessage message) {
    final data = message.data;
    final type = (data['type'] as String?) ?? '';
    final chatId = (data['chat_id'] ?? data['chatId']) as String?;
    final postId = (data['post_id'] ?? data['postId']) as String?;
    debugPrint('[NAV][NOTIFICATION_OPEN] type=$type chatId=$chatId postId=$postId');

    // Defer navigation until the navigator context is available.
    // getInitialMessage() fires before the widget tree is built on terminated-app launches.
    void navigate() {
      final context = _navigatorKey.currentContext;
      if (context == null || !context.mounted) {
        debugPrint('[NAV][NOTIFICATION_OPEN] context not ready - deferring to next frame');
        WidgetsBinding.instance.addPostFrameCallback((_) => navigate());
        return;
      }
      debugPrint('[NAV][ROUTE_RESOLVED] type=$type');
      unawaited(_routeNotification(context, type: type, chatId: chatId, postId: postId, data: data));
    }

    navigate();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        // Eager: the launch feed is loaded from this constructor, and holding
        // the splash for a provider that has not been built yet would mean
        // waiting out the whole deadline on every launch.
        ChangeNotifierProvider(
          lazy: false,
          create: (_) => AppProvider(initialTheme: widget.initialTheme),
        ),
        ChangeNotifierProvider(create: (_) => AuthProvider()..initialize()),
        ChangeNotifierProvider(create: (_) => LocaleProvider()),
        ChangeNotifierProvider(create: (_) => ConnectivityProvider()),
        ChangeNotifierProvider(create: (_) => LocationProvider()),
      ],
      child: _SyncOnReconnect(
        // Selector, not Consumer2. This builder owns the ENTIRE MaterialApp, and
        // AppProvider notifies on every search keystroke, every filter change,
        // every load transition and every feed install — so a Consumer rebuilt
        // the whole app tree dozens of times during a single launch, and
        // re-issued the system-overlay platform call each time. The bars
        // visibly fought the splash's own declaration as a result. Only the
        // theme choice can change anything here.
        //
        // LocaleProvider is deliberately not watched: AppLocalizationsLoader
        // watches it itself, which is the only place the language is read.
        child: Selector<AppProvider, ThemePreference>(
          selector: (_, appProvider) => appProvider.themePreference,
          builder: (context, themePreference, _) {
            // Resolved here rather than read from a boolean: under Device
            // Default the effective brightness comes from the platform, and
            // didChangePlatformBrightness above rebuilds this when it flips.
            final isDark = themePreference.isDark(
              WidgetsBinding.instance.platformDispatcher.platformBrightness,
            );

            // ONE OWNER FOR THE SYSTEM BARS. This annotation sits above every
            // route, so the bars are re-declared on every composite and cannot
            // go stale when a screen that styled them is popped. The splash and
            // the image viewer override it deeper in the tree and revert on
            // their own. See lib/theme/system_bars.dart.
            return SystemBars(
              brightness: isDark ? Brightness.dark : Brightness.light,
              child: AppLocalizationsLoader(
                child: MaterialApp(
                  navigatorKey: _navigatorKey,
                  scaffoldMessengerKey: _scaffoldMessengerKey,
                  title: 'Help24',
                  debugShowCheckedModeBanner: false,
                  theme: AppTheme.lightTheme,
                  darkTheme: AppTheme.darkTheme,
                  themeMode: themePreference.themeMode,
                  locale: const Locale('en'),
                  localizationsDelegates: const [appLocalizationsDelegate],
                  supportedLocales: const [
                    Locale('en'),
                    Locale('sw'),
                  ],
                  // Offline is a background state, not global chrome: the subtle
                  // indicator lives inside the home shell (below the OS status
                  // bar), never as a full-app overlay. Pushed routes handle
                  // offline contextually instead — silent auto-refresh on
                  // reconnect (ReconnectListener), ErrorRetryView on a failed
                  // load, and ErrorMapper's "You're offline" on actions.
                  home: StartupGate(bootstrapFuture: _bootstrapFuture),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class StartupGate extends StatefulWidget {
  final Future<void>? bootstrapFuture;

  const StartupGate({super.key, this.bootstrapFuture});

  @override
  State<StartupGate> createState() => _StartupGateState();
}

/// Holds the branded splash over a LIVE app until the launch has settled.
///
/// WHY THE APP IS BUILT UNDERNEATH RATHER THAN AFTER
/// -------------------------------------------------
/// The obvious shape — render the splash, then swap in HomeScreen — is wrong in
/// a way that reintroduces the exact bug the splash exists to fix. HomeScreen
/// and Discover do real work in `initState` and their first post-frame
/// callback: the viewer identity is handed to the ranking engine, the urgent
/// list is loaded, and the sponsored slots are fetched. Deferring all of that
/// until after the swap means it lands ON a visible feed — and sponsored slots
/// in particular are INSERTED into the list ([FeedComposer]), so every card
/// below the first one shifts down a second after Discover appears. That is a
/// feed blink with a different cause and identical symptoms.
///
/// Building the app first and covering it with an opaque splash gives that work
/// the same free window every other launch path gets. What is revealed is
/// finished: ranked, composed, and not about to move.
///
/// The splash also FADES OUT over the app rather than the app fading in over
/// the splash. A crossfade blends two half-transparent layers, which on a light
/// theme washes the brand field through white and reads as a flash; fading one
/// opaque layer away just reveals what is behind it.
class _StartupGateState extends State<StartupGate> {
  /// Whether the launch has finished. Drives the splash's fade-out.
  ///
  /// Set exactly once. There is no path back: a launch happens per process, and
  /// re-entering it would mean putting the splash over a running app.
  bool _open = false;

  /// Whether the fade has finished and the splash can leave the tree entirely.
  bool _splashRetired = false;

  /// Whether this install accepted the current terms. When it has not, the
  /// terms screen sits between the app and the splash: the app still builds
  /// underneath (so the feed is ready the moment they agree), the splash
  /// fades off as usual, and what it reveals is the terms.
  bool _termsAccepted = TermsAcceptance.isAccepted;

  static const Duration _fade = Duration(milliseconds: 240);

  @override
  void initState() {
    super.initState();
    // If this appears twice in one launch trace, the splash is not "showing
    // twice" — the gate is being REBUILT FROM SCRATCH, which resets `_open`.
    debugPrint('[LAUNCH] +${LaunchSequence.sinceStart}ms StartupGate created');
    unawaited(
      (widget.bootstrapFuture ?? Future<void>.value()).then((_) async {
        if (!mounted) return;
        await context.read<AuthProvider>().initialize();
      }),
    );

    // THE LAUNCH CAN FINISH BEFORE THIS WIDGET EXISTS.
    //
    // The deadline is armed in main(), but nothing can be painted until Flutter
    // has built a tree — and on a slow device that is seconds, not frames. On a
    // Galaxy A21s the launch handed over at +3518ms and this widget was not
    // created until +4280ms. Painting a splash here would put a fresh brand
    // screen in front of somebody three quarters of a second AFTER the app was
    // ready, then fade it out again: literally a second splash.
    //
    // The Android window background has been showing the badge continuously the
    // whole time, so handing straight to the app is the seamless move — the
    // logo never leaves the screen, and the app simply appears under it.
    if (LaunchSequence.handedOver) {
      debugPrint('[LAUNCH] +${LaunchSequence.sinceStart}ms launch already over '
          '- handing straight to the app, no Flutter splash');
      _open = true;
      _splashRetired = true;
      LaunchSequence.lift();
      return;
    }

    // Hold the splash until the feed is final, or the deadline expires —
    // whichever comes first. `ready` never completes with an error and is
    // always completed by the deadline, so this cannot strand the app.
    unawaited(LaunchSequence.ready.then((_) {
      if (!mounted) return;
      // ONE FRAME BETWEEN "THE FEED IS FINAL" AND "SHOW IT".
      //
      // The provider marks the launch final and then notifies, so the shell
      // rebuilds in the very next frame. Starting the fade in that same frame
      // would uncover a Discover in the middle of its own state transition —
      // the feed fading in over itself, which looks exactly like the blink this
      // whole mechanism exists to remove. Waiting for the frame to be painted
      // costs ~16ms and guarantees what is revealed is settled. (While the
      // launch is still marked as holding, that transition is instantaneous —
      // see DiscoverScreen._crossfade — so one frame really is enough.)
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // Announce the handover BEFORE the rebuild: a snapshot landing in the
        // same microtask must already be answering to FeedArrival rather than
        // to the "nothing is on screen" launch rule.
        LaunchSequence.lift();
        setState(() => _open = true);
      });
    }));
  }

  @override
  void dispose() {
    debugPrint('[LAUNCH] +${LaunchSequence.sinceStart}ms StartupGate DISPOSED '
        '(open=$_open) - anything after this is a second launch screen');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        // Same position and type whether or not the terms are showing, so
        // accepting them never rebuilds Home from scratch; only its
        // semantics are hidden from screen readers while it is covered.
        ExcludeSemantics(
          key: const ValueKey('home'),
          excluding: !_termsAccepted,
          child: const HomeScreen(),
        ),
        if (!_termsAccepted)
          TermsAcceptanceScreen(
            key: const ValueKey('terms'),
            onAccepted: () => setState(() => _termsAccepted = true),
          ),
        if (!_splashRetired)
          // Absorbs taps for as long as it is opaque, so nothing can be
          // triggered through a screen the user cannot see.
          AbsorbPointer(
            absorbing: !_open,
            child: AnimatedOpacity(
              opacity: _open ? 0 : 1,
              duration: _fade,
              curve: Curves.easeOut,
              onEnd: () {
                if (_open && mounted) setState(() => _splashRetired = true);
              },
              child: const LaunchSplash(),
            ),
          ),
      ],
    );
  }
}

class _SyncOnReconnect extends StatefulWidget {
  final Widget child;

  const _SyncOnReconnect({required this.child});

  @override
  State<_SyncOnReconnect> createState() => _SyncOnReconnectState();
}

class _SyncOnReconnectState extends State<_SyncOnReconnect> {
  StreamSubscription<void>? _sub;

  @override
  void initState() {
    super.initState();
    // One subscription to the single reconnect edge source drives the app-wide
    // refresh of the AppProvider-backed datasets (posts, jobs, conversations).
    // Per-screen loaders subscribe to the same stream via ReconnectListener, so
    // there is exactly one definition of "reconnected" in the app.
    _sub = context.read<ConnectivityProvider>().onReconnect.listen((_) {
      if (!mounted) return;
      context
          .read<AppProvider>()
          .refreshAll(reason: FeedInvalidation.reconnected);
      final uid = context.read<AuthProvider>().currentUserId;
      if (uid != null && uid.isNotEmpty) {
        context.read<AppProvider>().loadConversations(uid);
        context.read<AppProvider>().loadMyApplications(uid);
        // The register re-syncs app-wide, not just when its screen is open —
        // the bell is visible on Discover, so an unread count that only caught
        // up after a visit to Notifications would be wrong everywhere else.
        // A refresh can only replace rows with newer ones; it never clears.
        unawaited(NotificationStore.instance.refresh());
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}